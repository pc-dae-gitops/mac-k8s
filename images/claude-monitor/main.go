// The Claude monitor watches a Kubernetes cluster, through the Kubernetes API, its metrics and logs backends and the
// alerts sent to it, and raises issues for the Claude agent on the cluster's configuration repository, see README.md.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	"k8s.io/client-go/dynamic"
	"k8s.io/client-go/kubernetes"
	"k8s.io/client-go/rest"
	"k8s.io/client-go/tools/clientcmd"

	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/config"
	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/github"
	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/monitor"
	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/sources"
	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/triage"
)

var version = "dev"

func main() {
	configPath := flag.String("config", "/etc/claude-monitor/config.yaml", "the configuration file, empty for none")
	check := flag.Bool("check", false, "load and print the configuration, with its defaults, and exit")
	poll := flag.Bool("poll", false, "poll the active modes' sources once, print the problems they see, and exit, without GitHub or Claude")
	flag.Parse()
	log := slog.New(slog.NewJSONHandler(os.Stderr, nil))
	if err := run(*configPath, *check, *poll, log); err != nil {
		log.Error("the Claude monitor failed", "error", err)
		os.Exit(1)
	}
}

func kubeConfig() (*rest.Config, error) {
	if c, err := rest.InClusterConfig(); err == nil {
		return c, nil
	}
	rules := clientcmd.NewDefaultClientConfigLoadingRules()
	return clientcmd.NewNonInteractiveDeferredLoadingClientConfig(rules, &clientcmd.ConfigOverrides{}).ClientConfig()
}

func run(configPath string, check, poll bool, log *slog.Logger) error {
	cfg, err := config.Load(configPath)
	if err != nil {
		return err
	}
	if check {
		enc := json.NewEncoder(os.Stdout)
		enc.SetIndent("", "  ")
		return enc.Encode(cfg)
	}
	srcs, alerts, err := makeSources(cfg)
	if err != nil {
		return err
	}
	if poll {
		return pollOnce(srcs)
	}
	log.Info("starting the Claude monitor", "version", version, "cluster", cfg.ClusterName, "repository", cfg.ConfigRepo,
		"modes", strings.Join(cfg.Modes, ","))

	keyPEM, err := os.ReadFile(cfg.GitHub.PrivateKeyFile)
	if err != nil {
		return fmt.Errorf("reading the GitHub App's private key: %w", err)
	}
	key, err := github.ParsePrivateKey(keyPEM)
	if err != nil {
		return err
	}
	gh, err := github.New(cfg.GitHub.APIURL, cfg.GitHub.AppID, cfg.GitHub.InstallationID, key, cfg.ConfigRepo)
	if err != nil {
		return err
	}

	var triager triage.Triager = triage.Off{}
	if *cfg.Triage.Enabled {
		triager = triage.FromConfig(cfg.Triage)
	}
	m := monitor.New(cfg, srcs, triager, gh, log)

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, _ *http.Request) {
		if !m.Healthy() {
			http.Error(w, "the monitor hasn't polled recently", http.StatusServiceUnavailable)
			return
		}
		fmt.Fprintln(w, "ok")
	})
	mux.HandleFunc("/status", func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		enc := json.NewEncoder(w)
		enc.SetIndent("", "  ")
		_ = enc.Encode(m.Status())
	})
	if alerts != nil {
		mux.Handle("/alerts", alerts)
	}
	server := &http.Server{Addr: cfg.Listen, Handler: mux, ReadHeaderTimeout: 10 * time.Second}
	go func() {
		if err := server.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			log.Error("the HTTP server failed", "error", err)
			stop()
		}
	}()

	// GitHub may be briefly unreachable when the pod starts, retry for a few minutes
	for attempt := 1; ; attempt++ {
		err := m.Start(ctx)
		if err == nil {
			break
		}
		if attempt == 10 || ctx.Err() != nil {
			return err
		}
		log.Warn("can't start, retrying", "error", err, "attempt", attempt)
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(time.Duration(attempt) * 10 * time.Second):
		}
	}
	m.Run(ctx)
	shutdown, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	return server.Shutdown(shutdown)
}

// makeSources makes the active modes' sources, and returns the alerts source too, for its webhook, nil if it isn't
// active
func makeSources(cfg *config.Config) ([]sources.Source, *sources.Alerts, error) {
	var srcs []sources.Source
	var alerts *sources.Alerts
	if cfg.Active(config.ModeK8s) || cfg.Active(config.ModeMetrics) || cfg.Active(config.ModeLogs) {
		rc, err := kubeConfig()
		if err != nil {
			return nil, nil, fmt.Errorf("connecting to the cluster: %w", err)
		}
		rc.UserAgent = "claude-monitor/" + version
		client, err := kubernetes.NewForConfig(rc)
		if err != nil {
			return nil, nil, err
		}
		if cfg.Active(config.ModeK8s) {
			dyn, err := dynamic.NewForConfig(rc)
			if err != nil {
				return nil, nil, err
			}
			srcs = append(srcs, sources.NewK8s(cfg.K8s, client, dyn))
		}
		if cfg.Active(config.ModeMetrics) {
			q, err := sources.NewMetrics(cfg.Metrics, client)
			if err != nil {
				return nil, nil, err
			}
			srcs = append(srcs, q)
		}
		if cfg.Active(config.ModeLogs) {
			q, err := sources.NewLogs(cfg.Logs, client)
			if err != nil {
				return nil, nil, err
			}
			srcs = append(srcs, q)
		}
	}
	if cfg.Active(config.ModeAlerts) {
		alerts = sources.NewAlerts(cfg.Alerts, os.Getenv("ALERTS_TOKEN"))
		srcs = append(srcs, alerts)
	}

	return srcs, alerts, nil
}

// pollOnce polls each source and prints what it sees, as JSON
func pollOnce(srcs []sources.Source) error {
	out := map[string]any{}
	for _, s := range srcs {
		problems, err := s.Poll(context.Background())
		entry := map[string]any{"problems": problems, "status": s.Status()}
		if err != nil {
			entry["error"] = err.Error()
		}
		out[s.Mode()] = entry
	}
	enc := json.NewEncoder(os.Stdout)
	enc.SetIndent("", "  ")
	return enc.Encode(out)
}
