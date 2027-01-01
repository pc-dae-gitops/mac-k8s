"""A small Kubernetes API client, for the recovery actions, issue #136: GET, a plain text GET for pods' logs, issue
#251, a JSON merge PATCH and DELETE, with the
server's own ServiceAccount token, read afresh each request as the kubelet rotates it.

The transport is a function, so the tests use a fake API server instead of a cluster.
"""

import json
import os
import ssl
import urllib.error
import urllib.parse
import urllib.request
from typing import Callable, Optional, Tuple

SA_DIR = "/var/run/secrets/kubernetes.io/serviceaccount"
# The key a plain text answer, e.g. a pod's log, comes under from the transport
TEXT = "_text"

# (method, path, body, content type) -> (status, parsed JSON body or None)
Transport = Callable[[str, str, Optional[dict], str], Tuple[int, Optional[dict]]]


class KubeError(Exception):
    def __init__(self, method: str, path: str, status: int, body: Optional[dict]):
        self.status = status
        message = (body or {}).get("message", "") if isinstance(body, dict) else ""
        super().__init__(f"{method} {path}: {status} {message}".strip())


def in_cluster_transport(method: str, path: str, body: Optional[dict], content_type: str):
    host = os.environ["KUBERNETES_SERVICE_HOST"]
    port = os.environ.get("KUBERNETES_SERVICE_PORT", "443")
    host = f"[{host}]" if ":" in host else host
    with open(f"{SA_DIR}/token", encoding="utf-8") as f:
        token = f.read().strip()
    context = ssl.create_default_context(cafile=f"{SA_DIR}/ca.crt")
    headers = {"Authorization": f"Bearer {token}", "Accept": "application/json"}
    data = None
    if body is not None:
        data = json.dumps(body).encode()
        headers["Content-Type"] = content_type
    request = urllib.request.Request(f"https://{host}:{port}{path}", data=data, method=method, headers=headers)
    try:
        with urllib.request.urlopen(request, timeout=30, context=context) as r:
            raw = r.read()
            if raw and "json" not in (r.headers.get("Content-Type") or "application/json"):
                # A pod's log, issue #251, is plain text
                return r.status, {TEXT: raw.decode("utf-8", errors="replace")}
            return r.status, json.loads(raw) if raw else None
    except urllib.error.HTTPError as e:
        raw = e.read() or b""
        try:
            return e.code, json.loads(raw) if raw else None
        except ValueError:
            return e.code, None


def own_namespace() -> str:
    """The server's namespace, from the chart's POD_NAMESPACE, else its ServiceAccount's."""
    if os.environ.get("POD_NAMESPACE"):
        return os.environ["POD_NAMESPACE"]
    try:
        with open(f"{SA_DIR}/namespace", encoding="utf-8") as f:
            return f.read().strip()
    except OSError:
        return ""


class Kube:
    def __init__(self, transport: Transport = in_cluster_transport):
        self.transport = transport

    def _call(self, method: str, path: str, body: Optional[dict] = None,
              content_type: str = "application/json") -> Optional[dict]:
        status, data = self.transport(method, path, body, content_type)
        if status >= 300:
            raise KubeError(method, path, status, data)
        return data

    def get(self, path: str, params: Optional[dict] = None) -> Optional[dict]:
        if params:
            path += "?" + urllib.parse.urlencode(params)
        return self._call("GET", path)

    def text(self, path: str, params: Optional[dict] = None) -> str:
        """A plain text GET, e.g. a pod's log, issue #251."""
        if params:
            path += "?" + urllib.parse.urlencode(params)
        data = self._call("GET", path)
        if isinstance(data, dict) and TEXT in data:
            return data[TEXT]
        return json.dumps(data) if data is not None else ""

    def merge_patch(self, path: str, patch: dict) -> Optional[dict]:
        return self._call("PATCH", path, patch, "application/merge-patch+json")

    def delete(self, path: str, uid: Optional[str] = None, dry_run: bool = False,
               propagation: Optional[str] = None) -> Optional[dict]:
        """Deletes it, with a uid only if it is still the object that was checked, default propagation. Returns the
        API server's answer: a Status once it has gone, or the object, with its deletionTimestamp, while finalizers
        hold it. dry_run asks the API server to check the delete without making it, dryRun All, issue #164: 404 when
        the object has gone, the object while it is still there. propagation sets propagationPolicy, e.g. Background,
        so a Job's pods go with it, as the API's default for a Job orphans them, issue #242."""
        options: dict = {"apiVersion": "v1", "kind": "DeleteOptions"}
        if uid:
            options["preconditions"] = {"uid": uid}
        if dry_run:
            options["dryRun"] = ["All"]
        if propagation:
            options["propagationPolicy"] = propagation
        return self._call("DELETE", path, options)
