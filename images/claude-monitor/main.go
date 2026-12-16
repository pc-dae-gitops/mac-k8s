// The Claude monitor is a thin bridge from alerts to GitHub issues for the Claude agent: the alerting stack sends its
// notifications to its webhook and it raises, comments on and closes one issue per alert group. For a cluster without
// an alerting stack, its k8s mode checks the cluster through the Kubernetes API instead. See README.md.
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
	"sync"
	"syscall"
	"time"

	"k8s.io/client-go/dynamic"
	"k8s.io/client-go/kubernetes"
	"k8s.io/client-go/rest"
	"k8s.io/client-go/tools/clientcmd"

	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/bridge"
	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/config"
	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/fallback"
	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/github"
	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/sources"
)

var version = "dev"

func main() {
	configPath := flag.String("config", "/etc/claude-monitor/config.yaml", "the configuration file, empty for none")
	check := flag.Bool("check", false, "load and print the configuration, with its defaults, and exit")
	poll := flag.Bool("poll", false, "check the cluster once, as the k8s mode does, print the problems it finds, and exit, without GitHub")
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

func k8sChecks(cfg *config.Config) (*sources.K8s, error) {
	rc, err := kubeConfig()
	if err != nil {
		return nil, fmt.Errorf("connecting to the cluster: %w", err)
	}
	rc.UserAgent = "claude-monitor/" + version
	client, err := kubernetes.NewForConfig(rc)
	if err != nil {
		return nil, err
	}
	dyn, err := dynamic.NewForConfig(rc)
	if err != nil {
		return nil, err
	}
	return sources.NewK8s(cfg.K8s, client, dyn), nil
}

// repos makes and keeps a GitHub client per repository
func repos(base *github.Client) bridge.Repos {
	var mu sync.Mutex
	clients := map[string]*github.Client{base.Repository(): base}
	return func(repository string) (bridge.Issues, error) {
		mu.Lock()
		defer mu.Unlock()
		if c, ok := clients[repository]; ok {
			return c, nil
		}
		c, err := base.ForRepo(repository)
		if err != nil {
			return nil, err
		}
		clients[repository] = c
		return c, nil
	}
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
	if poll {
		k, err := k8sChecks(cfg)
		if err != nil {
			return err
		}
		problems, err := k.Poll(context.Background())
		if err != nil {
			return err
		}
		enc := json.NewEncoder(os.Stdout)
		enc.SetIndent("", "  ")
		return enc.Encode(problems)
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
	b := bridge.New(cfg, repos(gh), log)

	var fb *fallback.Fallback
	if cfg.Active(config.ModeK8s) {
		k, err := k8sChecks(cfg)
		if err != nil {
			return err
		}
		fb = fallback.New(cfg.K8s, k, b.Handle, log)
	}
	var alerts *sources.Alerts
	if cfg.Active(config.ModeAlerts) {
		alerts = sources.NewAlerts(os.Getenv("ALERTS_TOKEN"), b.Handle)
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, _ *http.Request) {
		if fb != nil && !fb.Healthy() {
			http.Error(w, "the k8s mode hasn't checked the cluster recently", http.StatusServiceUnavailable)
			return
		}
		fmt.Fprintln(w, "ok")
	})
	mux.HandleFunc("/status", func(w http.ResponseWriter, _ *http.Request) {
		st := map[string]any{"version": version, "cluster": cfg.ClusterName, "repository": cfg.ConfigRepo,
			"modes": cfg.Modes, "bridge": b.Status()}
		if alerts != nil {
			st["alerts"] = alerts.Status()
		}
		if fb != nil {
			st["k8s"] = fb.Status()
		}
		w.Header().Set("Content-Type", "application/json")
		enc := json.NewEncoder(w)
		enc.SetIndent("", "  ")
		_ = enc.Encode(st)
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

	if fb != nil {
		// Carry on with the k8s mode's open issues, GitHub may be briefly unreachable when the pod starts
		for attempt := 1; ; attempt++ {
			restored, err := b.OpenIssues(ctx, config.ModeK8s)
			if err == nil {
				fb.Restore(restored)
				break
			}
			if attempt == 10 || ctx.Err() != nil {
				return err
			}
			log.Warn("can't list the open issues, retrying", "error", err, "attempt", attempt)
			select {
			case <-ctx.Done():
				return ctx.Err()
			case <-time.After(time.Duration(attempt) * 10 * time.Second):
			}
		}
		go fb.Run(ctx)
	}

	ticker := time.NewTicker(time.Minute)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			shutdown, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			return server.Shutdown(shutdown)
		case <-ticker.C:
			if err := b.CheckWatchdog(ctx); err != nil {
				log.Error("can't raise or resolve the watchdog's issue", "error", err)
			}
		}
	}
}
