#!/usr/bin/env python3
"""Gate: the compose files keep every container locked down.

Spec (Phase 2): "Containers run as non-root with read-only root filesystems.
`docker compose config` shows no published port except `127.0.0.1:8080`."

Runs `docker compose config --format json` for each stack variant and checks:
  * default stack (no profiles): exactly one published port, 127.0.0.1:8080 -> caddy:8080
  * every variant (all profiles, dev and drill overlays): every published port is bound to
    127.0.0.1; every service is read_only, drops ALL capabilities, adds none, sets
    no-new-privileges, runs as a numeric non-root user, has a memory limit and rotated logs;
    nothing is privileged or shares host namespaces; the Docker socket is never mounted;
    recs-model has no network; read-only mounts stay read-only; node-exporter is on internal
    networks only and never mounts the host root; the host firewall's status has its own
    exporter (firewall-exporter), which mounts only the directory deploy/firewall.sh writes,
    read-only, and which Prometheus scrapes as its own job (deploy/monitoring/prometheus.yml);
    every image is either one of the project's own (intermission-<name>:${TAG}, <name> from
    lib.sh IMAGES) or pinned by digest (@sha256:<64 hex>); every bind of a path in the repository
    checkout (outside data/) uses the long syntax with create_host_path: false, so a missing file
    is an error instead of a root-owned directory Docker creates in the checkout; our images have
    pull_policy: never; no service has build:; no named volume binds a host path and no config
    or secret comes from a file.
  * before rendering: a canary compose file shows that this Compose renders binds the way the
    bind check expects; the compose files as written name our images intermission-<name>:${TAG}
    and give no other image a variable; every profile of every overlay set is rendered.
  * rendering uses a minimal environment (PATH, HOME, DOCKER_*), never the caller's TAG, RECS_*
    or COMPOSE_* variables. deploy/tests/test_check_compose.py tests these checks themselves.
  * dev overlay: its own project name (intermission-dev), no published port and no writable
    data path shared with production.

Usage: deploy/tests/check_compose.py   (uses deploy/.env.example; needs docker compose)
"""
import ipaddress
import json
import os
import re
import subprocess
import sys

DEPLOY = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


# Where deploy/firewall.sh (run as root) writes its status, and the only host path the
# firewall exporter may mount in production. A literal here, checked against firewall.sh, so a
# change to either one fails this gate instead of moving the mount (to /run itself, say).
FIREWALL_METRICS_DIR = "/run/intermission-firewall-metrics"
# Host paths no monitoring exporter may mount: the root, and the directories that hold the
# Docker socket (a read-only bind still lets a process connect to a socket).
FORBIDDEN_SOURCES = {"/", "/run", "/var/run", "/var", "/run/docker.sock", "/var/run/docker.sock"}


def firewall_metrics_dir_in_script():
    with open(os.path.join(DEPLOY, "firewall.sh")) as f:
        for line in f:
            m = re.match(r'^METRICS_DIR="\$\{RECS_FW_METRICS_DIR:-(/[^}]+)\}"$', line.strip())
            if m:
                return m.group(1)
    return None


ENV_EXAMPLE = os.path.join(DEPLOY, ".env.example")
OVERLAYS = ("compose.dev.yaml", "compose.drill.yaml")
REPO = os.path.dirname(DEPLOY)
# The gitignored data tree (RECS_DATA_DIR and RECS_DEV_DATA_DIR default to it in .env.example):
# deploy/init-data.sh creates its directories, so its binds are not checkout paths.
DATA_TREE = os.path.join(REPO, "data")

# TAG is set to this when rendering, overriding .env.example: the project's own images must take
# their tag from ${TAG}, so one written with a fixed tag (or none) does not match and needs a
# digest pin like any third-party image.
TAG_SENTINEL = "tag-from-env"
# A third-party image: [registry/]repository[:tag]@sha256:<64 hex>, nothing after the digest.
DIGEST_PINNED = re.compile(r"^[a-z0-9]+(?:[._/:-][a-z0-9]+)*(?::[A-Za-z0-9_][A-Za-z0-9_.-]{0,127})?"
                           r"@sha256:[0-9a-f]{64}$")


def own_image_names():
    """The project's images, from lib.sh IMAGES (what build.sh builds, fetch-images.sh verifies
    and check_images.sh inspects): intermission-<name>:${TAG}, built here or verified from GHCR."""
    with open(os.path.join(DEPLOY, "lib.sh")) as f:
        for line in f:
            m = re.match(r"^IMAGES=\(([a-z ]+)\)$", line.strip())
            if m:
                return {f"intermission-{n}" for n in m.group(1).split()}
    return set()

VARIANTS = {
    "default": ([], []),
    "all-profiles": ([], ["jobs", "monitoring", "dashboards", "check"]),
    "monitoring": ([], ["monitoring"]),
    "dev": (["compose.dev.yaml"], ["jobs", "monitoring", "dashboards", "check"]),
    "drill": (["compose.drill.yaml"], ["jobs"]),
    # Every profile with the drill overlay too (check_profile_coverage).
    "drill-all-profiles": (["compose.drill.yaml"], ["jobs", "monitoring", "dashboards", "check"]),
}

# Mounts that must stay read-only: (service, container target).
READ_ONLY_MOUNTS = {
    ("api", "/srv/data/reports"),
    ("model", "/srv/data/artifacts"),
    ("model-check", "/srv/data/artifacts"),
    ("train", "/srv/data/raw"),
    ("train", "/srv/data/exports"),
    ("train", "/srv/configs"),
    ("prometheus", "/etc/prometheus/prometheus.yml"),
    ("prometheus", "/etc/prometheus/alerts"),
    ("node-exporter", "/host"),
    ("node-exporter", "/host/data"),
    ("node-exporter", "/textfile"),
    ("firewall-exporter", "/textfile"),
    ("alertmanager", "/etc/alertmanager/alertmanager.yml"),
    ("alertmanager", "/etc/alertmanager/secrets"),
}

errors = []


def fail(variant, msg):
    errors.append(f"[{variant}] {msg}")


def run_compose(cmd, cwd=None):
    """Runs a docker compose command and returns its stdout. On failure, prints the command and
    compose's own error output, then exits: the reason is compose's, not a Python traceback."""
    r = subprocess.run(cmd, capture_output=True, text=True, env=minimal_env(), cwd=cwd)
    if r.returncode != 0:
        print(f"FAIL: command exited {r.returncode}: {' '.join(cmd)}", file=sys.stderr)
        print(r.stderr.rstrip() or "(no error output)", file=sys.stderr)
        raise SystemExit(2)
    return r.stdout


def compose_profiles(overlays):
    cmd = ["docker", "compose", "--project-directory", DEPLOY, "--env-file", ENV_EXAMPLE,
           "-f", os.path.join(DEPLOY, "compose.yaml")]
    for o in overlays:
        cmd += ["-f", os.path.join(DEPLOY, o)]
    out = run_compose(cmd + ["config", "--profiles"])
    return {line.strip() for line in out.splitlines() if line.strip()}


def compose_config(overlays, profiles):
    cmd = ["docker", "compose", "--project-directory", DEPLOY, "--env-file", ENV_EXAMPLE,
           "-f", os.path.join(DEPLOY, "compose.yaml")]
    for o in overlays:
        cmd += ["-f", os.path.join(DEPLOY, o)]
    for p in profiles:
        cmd += ["--profile", p]
    cmd += ["config", "--format", "json"]
    return json.loads(run_compose(cmd))


def published(cfg):
    for name, svc in cfg["services"].items():
        for p in svc.get("ports") or []:
            yield name, p


def check_service(variant, name, svc, networks):
    if svc.get("read_only") is not True:
        fail(variant, f"{name}: read_only is not true")
    if "ALL" not in (svc.get("cap_drop") or []):
        fail(variant, f"{name}: cap_drop does not include ALL")
    if svc.get("cap_add"):
        fail(variant, f"{name}: cap_add {svc['cap_add']}")
    if "no-new-privileges:true" not in (svc.get("security_opt") or []):
        fail(variant, f"{name}: missing security_opt no-new-privileges:true")
    user = str(svc.get("user") or "")
    uid = user.split(":")[0]
    if not uid.isdigit() or int(uid) == 0:
        fail(variant, f"{name}: user {user!r} is not a numeric non-root UID")
    if svc.get("privileged"):
        fail(variant, f"{name}: privileged")
    for ns in ("pid", "ipc", "userns_mode", "uts"):
        if svc.get(ns) == "host":
            fail(variant, f"{name}: {ns}: host")
    if svc.get("network_mode") == "host":
        fail(variant, f"{name}: network_mode: host")
    if not svc.get("mem_limit") and not (svc.get("deploy") or {}).get("resources", {}).get("limits", {}).get("memory"):
        fail(variant, f"{name}: no memory limit")
    if not svc.get("pids_limit"):
        fail(variant, f"{name}: no pids_limit")
    log = svc.get("logging") or {}
    if log.get("driver") != "json-file" or (log.get("options") or {}).get("max-size") != "50m":
        fail(variant, f"{name}: logging is not json-file with max-size 50m")
    for v in svc.get("volumes") or []:
        src, tgt = str(v.get("source", "")), v.get("target", "")
        if "docker.sock" in src or "docker.sock" in tgt:
            fail(variant, f"{name}: mounts the Docker socket")
        if (name, tgt) in READ_ONLY_MOUNTS and not v.get("read_only"):
            fail(variant, f"{name}: {tgt} must be mounted read-only")
        if src == "/" and not v.get("read_only"):
            fail(variant, f"{name}: host / mounted read-write")
    if name in ("model", "model-check") and svc.get("network_mode") != "none":
        fail(variant, f"{name}: must have network_mode: none")
    if name == "model-check" and any(
        (v.get("target") if isinstance(v, dict) else str(v)).startswith("/run/recs")
        for v in svc.get("volumes") or []
    ):
        fail(variant, "model-check: must not mount the model socket volume")
    if name == "api":
        for net in svc.get("networks") or {}:
            if net == "frontend":
                fail(variant, "api: must not join the frontend network")
        # Security audit SA1-2: the Go runtime collects garbage harder as the heap nears
        # GOMEMLIMIT instead of growing into the container limit and being OOM-killed.
        # (nightly.sh runs export-ratings as `compose run api`, so it inherits this too.)
        env = svc.get("environment") or {}
        if env.get("GOMEMLIMIT") != "512MiB":
            fail(variant, f"api: GOMEMLIMIT is {env.get('GOMEMLIMIT')!r}, want '512MiB'")
        limit = svc.get("mem_limit")
        if limit is not None and int(limit) <= 512 * 1024 * 1024:
            fail(variant, f"api: mem_limit {limit} must exceed GOMEMLIMIT (512MiB)")
    if name == "train":
        # The tuned per-model configs (configs/*.json) must reach production training; without
        # them recs-train silently falls back to model defaults. WORKDIR is /srv, so recs-train's
        # default --config-dir (configs) resolves to /srv/configs.
        if "/srv/configs" not in {v.get("target") for v in svc.get("volumes") or []}:
            fail(variant, "train: configs not mounted at /srv/configs")
    if name in ("api", "model"):
        targets = {v.get("target") for v in svc.get("volumes") or []}
        if "/run/recs" not in targets:
            fail(variant, f"{name}: model socket volume not mounted at /run/recs")


def check_image_pins(variant, cfg, own=None):
    """Issue #194: an image is one of ours (intermission-<name>:${TAG}, exactly) or is pinned by
    digest. Anything else, a third-party image with only a tag, could change under the same name."""
    own = own_image_names() if own is None else own
    if not own:
        fail(variant, "no IMAGES=(...) line in deploy/lib.sh: cannot tell the project's images apart")
    ours = {f"{n}:{TAG_SENTINEL}" for n in own}
    for name, svc in cfg["services"].items():
        img = svc.get("image")
        if not img:
            fail(variant, f"{name}: no image")
        elif img in ours:
            continue
        elif not DIGEST_PINNED.match(img):
            fail(variant, f"{name}: image {img!r} is not pinned by digest (@sha256:<64 hex>); only "
                          f"intermission-<name>:${{TAG}} images may go without one")


def within(path, root):
    return os.path.commonpath([path, root]) == root


def in_checkout(src):
    """True for a path in the repository checkout outside the gitignored data tree. Relative
    paths (compose renders absolute ones) count as in the checkout. Both the path as given and
    with symlinks resolved are compared, against the repo path as given and resolved."""
    if not os.path.isabs(src):
        return True
    src = os.path.normpath(src)
    for repo in {REPO, os.path.realpath(REPO)}:
        if within(src, repo) and not within(src, os.path.join(repo, "data")):
            return True
    real = os.path.realpath(src)
    return real != src and in_checkout(real)


def checkout_bind_findings(cfg):
    """Every bind of a checkout path (outside data/), as dicts: service, target, source,
    creates (Docker would create a missing source) and writable."""
    out = []
    for name, svc in cfg["services"].items():
        for v in svc.get("volumes") or []:
            if v.get("type") != "bind" or not in_checkout(str(v.get("source", ""))):
                continue
            opts = v.get("bind")
            out.append({"service": name, "target": v.get("target"), "source": str(v.get("source", "")),
                        "creates": not isinstance(opts, dict) or opts.get("create_host_path", False) is not False,
                        "writable": not v.get("read_only")})
    return out


def check_checkout_binds(variant, cfg):
    """Issue #195: a short-syntax bind (or a long one without `bind:`) of a missing host path makes
    Docker create it, as a root-owned directory; inside the checkout that breaks the next git
    checkout that brings the file back. Every bind of a checkout path (outside data/) sets
    create_host_path: false, which `docker compose config` renders as a `bind` mapping without
    create_host_path: true. A bind with no `bind` mapping at all is created like a short one.
    Returns the (service, target) of every checkout bind it checked."""
    found = checkout_bind_findings(cfg)
    for f in found:
        if f["creates"]:
            fail(variant, f"{f['service']}: bind {f['source']} -> {f['target']} lets Docker create the "
                          f"path: use the long syntax with bind: {{ create_host_path: false }}")
        if f["writable"]:
            fail(variant, f"{f['service']}: checkout path {f['source']} must be mounted read-only")
    return [(f["service"], f["target"]) for f in found]


# A bind every full render has. If it is not seen as a checkout bind, the checkout's path as
# compose renders it differs from REPO, and every checkout bind would pass unchecked.
KNOWN_CHECKOUT_BIND = ("prometheus", "/etc/prometheus/prometheus.yml")


def check_known_checkout_bind(variant, cfg):
    if variant != "all-profiles":
        return
    seen = {(f["service"], f["target"]) for f in checkout_bind_findings(cfg)}
    if KNOWN_CHECKOUT_BIND not in seen:
        fail(variant, f"{KNOWN_CHECKOUT_BIND} is not seen as a checkout bind (seen: {sorted(seen)}): "
                      f"the checkout path compose renders differs from {REPO}")


def check_pull_policy(variant, cfg, own=None):
    """Our images exist only locally (release.sh obtains and verifies them first; build.sh builds
    them): compose must never pull an intermission-* name from a registry (Docker Hub would be
    asked for docker.io/library/intermission-*)."""
    own = own_image_names() if own is None else own
    for name, svc in cfg["services"].items():
        repo = str(svc.get("image") or "").split(":")[0]
        if (repo in own or repo.startswith("intermission-")) and svc.get("pull_policy") != "never":
            fail(variant, f"{name}: image {svc.get('image')!r} needs pull_policy: never, "
                          f"has {svc.get('pull_policy')!r}")


def check_no_build(variant, cfg):
    """Images come from build.sh or the verified registry set, never from `compose build`."""
    for name, svc in cfg["services"].items():
        if "build" in svc:
            fail(variant, f"{name}: has build: (images come from deploy/build.sh or fetch-images.sh)")


def check_top_level_binds(variant, cfg):
    """Host paths reach containers only through service binds, which the checks above see: no
    named volume backed by a bind (driver_opts o=bind), no file-based configs or secrets."""
    for vol, spec in (cfg.get("volumes") or {}).items():
        o = str(((spec or {}).get("driver_opts") or {}).get("o", ""))
        if "bind" in o:
            fail(variant, f"volume {vol}: driver_opts o={o!r} binds a host path")
    for kind in ("configs", "secrets"):
        for key, spec in (cfg.get(kind) or {}).items():
            if (spec or {}).get("file"):
                fail(variant, f"{kind} {key}: file {spec['file']!r} mounts a host file")


RAW_IMAGE_LINE = re.compile(r"^\s*(?:-\s*)?image\s*:\s*(.*)$")
RAW_IMAGE_KEY = re.compile(r"""(?:^|[\s{,])['"]?image['"]?\s*:""")
OWN_RAW = re.compile(r"^(intermission-[a-z]+):\$\{TAG(?::\?[^}]*)?\}$")


def check_raw_images(fname, text, own=None):
    """The compose files as written: our images are literally intermission-<name>:${TAG} (or
    ${TAG:?message}); no other image takes any part of its name from a variable, so the rendered
    check above cannot be passed by an env file that happens to set it."""
    own = own_image_names() if own is None else own
    for n, line in enumerate(text.splitlines(), 1):
        code = re.sub(r"(^|\s)#.*$", "", line)
        m = RAW_IMAGE_LINE.match(code)
        if not m:
            if RAW_IMAGE_KEY.search(code):
                errors.append(f"[{fname}:{n}] write image: on a line of its own: {line.strip()}")
            continue
        raw = m.group(1).strip()
        val = raw.strip("'\"")
        if not val or raw[0] in ">|*&!":
            errors.append(f"[{fname}:{n}] write image: as a plain value on its line (no block "
                          f"scalar, alias, anchor, tag or empty value): {line.strip()}")
            continue
        if val.startswith("intermission-"):
            mo = OWN_RAW.match(val)
            if not mo or mo.group(1) not in own:
                errors.append(f"[{fname}:{n}] our image must be written intermission-<name>:${{TAG}}: {val}")
        elif "$" in val:
            errors.append(f"[{fname}:{n}] image {val!r} uses a variable: only our images may (TAG)")


def check_profile_coverage(variants, available):
    """Every profile of every overlay set is rendered by some variant with that overlay set,
    so a service in a new profile cannot escape every check. available: {overlays: profiles}."""
    for overlays, profiles in available.items():
        rendered = set()
        for o, p in variants.values():
            if tuple(o) == tuple(overlays):
                rendered |= set(p)
        missing = set(profiles) - rendered
        if missing:
            errors.append(f"[profiles] overlays {list(overlays) or ['(none)']}: profiles "
                          f"{sorted(missing)} are never rendered (add them to VARIANTS)")


def minimal_env(environ=None):
    """The environment compose renders with: nothing from the caller's shell that compose would
    read as a variable (TAG, RECS_*, COMPOSE_*), only what the docker CLI needs."""
    environ = os.environ if environ is None else environ
    env = {k: v for k, v in environ.items() if k in ("PATH", "HOME") or k.startswith("DOCKER_")}
    env["TAG"] = TAG_SENTINEL
    return env


CANARY_PROBE = os.path.join(DEPLOY, "canary-missing-path")


def canary_compose_text():
    p = CANARY_PROBE
    return f"""services:
  canary:
    image: canary@sha256:{"0" * 64}
    volumes:
      - {p}-short:/short:ro
      - type: bind
        source: {p}-nobind
        target: /nobind
        read_only: true
      - type: bind
        source: {p}-long
        target: /long
        read_only: true
        bind: {{ create_host_path: false }}
"""


def render_canary():
    import tempfile
    with tempfile.TemporaryDirectory() as d:
        f = os.path.join(d, "compose.yaml")
        with open(f, "w") as fh:
            fh.write(canary_compose_text())
        return json.loads(run_compose(["docker", "compose", "-p", "canary", "-f", f, "config",
                                       "--format", "json"], cwd=d))


def evaluate_canary(cfg):
    """Errors unless the bind check sees all three canary binds in the checkout and finds that
    exactly /short and /nobind would let Docker create their source."""
    found = checkout_bind_findings(cfg) if "services" in cfg else []
    seen = sorted(f["target"] for f in found)
    creates = sorted(f["target"] for f in found if f["creates"])
    if seen != ["/long", "/nobind", "/short"] or creates != ["/nobind", "/short"]:
        return [f"[canary] docker compose renders binds in a way this gate does not expect: "
                f"seen {seen}, would create {creates}; want all three seen, /nobind and /short "
                f"creating, /long not"]
    return []


def checkout_bind_canary():
    """Renders a tiny compose file and checks that the bind check classifies its three binds as
    expected, so a Compose version that renders binds differently fails this gate instead of
    passing it."""
    errors.extend(evaluate_canary(render_canary()))


def check_raw_compose_files():
    for fname in ("compose.yaml",) + OVERLAYS:
        with open(os.path.join(DEPLOY, fname)) as f:
            check_raw_images(fname, f.read())


def check_all_profiles_rendered():
    check_profile_coverage(VARIANTS, {tuple(o): compose_profiles(o) for o in
                                      [()] + [(x,) for x in OVERLAYS]})


def bind_sources(cfg):
    """Host paths bind-mounted by any service: {source: [(service, target, read_only)]}."""
    out = {}
    for name, svc in cfg["services"].items():
        for v in svc.get("volumes") or []:
            if v.get("type") == "bind":
                out.setdefault(v["source"], []).append((name, v["target"], bool(v.get("read_only"))))
    return out


def check_dev_isolated(prod, dev):
    """Dev must never touch production: own project name, own ports, own data directories."""
    variant = "dev"
    if dev.get("name") != "intermission-dev" or dev.get("name") == prod.get("name"):
        fail(variant, f"project name is {dev.get('name')!r} (prod {prod.get('name')!r}); want intermission-dev")
    prod_ports = {(p.get("host_ip"), str(p.get("published"))) for _, p in published(prod)}
    dev_ports = {(p.get("host_ip"), str(p.get("published"))) for _, p in published(dev)}
    if prod_ports & dev_ports:
        fail(variant, f"dev publishes production ports {sorted(prod_ports & dev_ports)}")
    if not any(n == "caddy" for n, _ in published(dev)):
        fail(variant, "dev caddy publishes no port")
    prod_src, dev_src = bind_sources(prod), bind_sources(dev)
    for src, uses in dev_src.items():
        if src not in prod_src:
            continue
        # Shared host paths are allowed only for read-only config (Caddyfile, rules, ...).
        if any(not ro for _, _, ro in uses) or any(not ro for _, _, ro in prod_src[src]) \
                or "/data" in src:
            fail(variant, f"dev mounts production path {src} ({uses})")
    for vol in dev.get("volumes") or {}:
        name = (dev["volumes"][vol] or {}).get("name", "")
        if name and not name.startswith("intermission-dev"):
            fail(variant, f"dev volume {vol} resolves to {name}")


def check_egress(variant, cfg):
    """Only recs-api joins egress, the one network the host firewall lets out
    (deploy/firewall.sh), and it resolves names through public resolvers, never the LAN's."""
    services = cfg["services"]
    on_egress = sorted(n for n, s in services.items() if "egress" in (s.get("networks") or {}))
    if "api" in services and on_egress != ["api"]:
        fail(variant, f"services on egress are {on_egress}, want only api")
    if "api" in services:
        public_dns(variant, "api", services["api"])


def public_dns(variant, name, svc):
    """A container that leaves the host resolves names through public resolvers, never the
    LAN's: the host firewall drops container traffic to the LAN, DNS included."""
    dns = svc.get("dns") or []
    if not dns:
        fail(variant, f"{name}: no dns servers set (it would use the host's LAN resolvers)")
    for a in dns:
        try:
            ip = ipaddress.ip_address(a)
        except ValueError:
            fail(variant, f"{name}: dns {a!r} is not an IP address")
            continue
        if not ip.is_global:
            fail(variant, f"{name}: dns {a} is not a public address")


def check_alerting(variant, cfg):
    """Alertmanager is the only service on `alerts`, its own way out (ntfy.sh, Healthchecks.io),
    which the host firewall lets out like recs-api's egress. It reaches nothing else: Prometheus
    talks to it over the internal metrics network, and it never joins backend, egress or
    frontend, so a compromised recs-api or Caddy cannot reach its API to silence alerts.
    Clustering (gossip on 9094) is off."""
    services, networks = cfg["services"], cfg.get("networks") or {}
    on_alerts = sorted(n for n, s in services.items() if "alerts" in (s.get("networks") or {}))
    am = services.get("alertmanager")
    if not am:
        if on_alerts:
            fail(variant, f"services on alerts are {on_alerts} without alertmanager")
        return
    if on_alerts != ["alertmanager"]:
        fail(variant, f"services on alerts are {on_alerts}, want only alertmanager")
    nets = set(am.get("networks") or {})
    if nets != {"metrics", "alerts"}:
        fail(variant, f"alertmanager networks are {sorted(nets)}, want alerts and metrics")
    if (networks.get("alerts") or {}).get("internal"):
        fail(variant, "network alerts is internal: alerts could not leave the host")
    prom = services.get("prometheus") or {}
    if "metrics" not in (prom.get("networks") or {}):
        fail(variant, "prometheus is not on the metrics network (cannot reach alertmanager)")
    cmd = am.get("command") or []
    if "--cluster.listen-address=" not in cmd:
        fail(variant, "alertmanager: clustering not disabled (--cluster.listen-address=)")
    public_dns(variant, "alertmanager", am)
    # Only Alertmanager may read the alert URLs in data/ops/alerting (group 10005): no other
    # service runs with that UID or GID.
    if str(am.get("user")) != "10005:10005":
        fail(variant, f"alertmanager: user {am.get('user')!r}, want '10005:10005'")
    for name, svc in services.items():
        if name != "alertmanager" and "10005" in str(svc.get("user") or "").split(":"):
            fail(variant, f"{name}: runs as {svc.get('user')!r}, which can read the alert URLs")
    # Alert payloads (externalURL, generatorURL) go to ntfy.sh: they name compose services,
    # never the host, so no host or tailnet name leaves with them.
    for name, flag in (("alertmanager", "--web.external-url=http://alertmanager:9093"),
                       ("prometheus", "--web.external-url=http://prometheus:9090")):
        if name in services and flag not in (services[name].get("command") or []):
            fail(variant, f"{name}: command lacks {flag}")
    for name, svc in services.items():
        if name in ("alertmanager", "prometheus") and svc.get("hostname"):
            fail(variant, f"{name}: sets hostname {svc['hostname']!r} (it would reach ntfy.sh)")
    # No other service may answer to the firewall exporter's name, or it would serve the
    # firewall's status in its place.
    for name, svc in services.items():
        if name == "firewall-exporter":
            continue
        names = {svc.get("hostname"), svc.get("container_name")}
        for net in (svc.get("networks") or {}).values():
            names |= set((net or {}).get("aliases") or [])
        if "firewall-exporter" in names:
            fail(variant, f"{name}: answers to the name firewall-exporter")
    # Prometheus takes series only from its scrapes: no receiver anything on backend (recs-api)
    # could push to, no admin or lifecycle API. A new flag has to be added here on purpose.
    prom = services.get("prometheus")
    if prom:
        # Ways to point the scrape target's name elsewhere, or pass flags the allowlist never sees.
        for key in ("entrypoint", "extra_hosts", "links", "external_links"):
            if prom.get(key):
                fail(variant, f"prometheus: sets {key}")
        allowed = {"--config.file=/etc/prometheus/prometheus.yml", "--storage.tsdb.path=/prometheus",
                   "--storage.tsdb.retention.time=30d", "--web.listen-address=0.0.0.0:9090",
                   "--web.external-url=http://prometheus:9090"}
        extra = [c for c in prom.get("command") or [] if c not in allowed]
        if extra:
            fail(variant, f"prometheus: flags not on the allowlist: {extra}")


def check_monitoring_networks(variant, cfg):
    """node-exporter sits only on internal networks; it never mounts the host root."""
    services, networks = cfg["services"], cfg.get("networks") or {}
    ne = services.get("node-exporter")
    if not ne:
        return
    for net in ne.get("networks") or {}:
        if (networks.get(net) or {}).get("internal") is not True:
            fail(variant, f"node-exporter joins non-internal network {net}")
    for v in ne.get("volumes") or []:
        if v.get("source") == "/":
            fail(variant, "node-exporter mounts the host root filesystem")
    prom = services.get("prometheus") or {}
    if not set(prom.get("networks") or {}) & set(ne.get("networks") or {}):
        fail(variant, "prometheus shares no network with node-exporter")
    check_firewall_exporter(variant, cfg)


def check_firewall_exporter(variant, cfg):
    """The firewall's status comes from its own exporter, which reads nothing but root's
    status directory, so no file the deploy user writes (node-exporter's data/ops/textfile)
    can stand in for it. The alerts match on its scrape job."""
    services, networks = cfg["services"], cfg.get("networks") or {}
    fe = services.get("firewall-exporter")
    if not fe:
        fail(variant, "no firewall-exporter service (the host firewall's status)")
        return
    for net in fe.get("networks") or {}:
        if (networks.get(net) or {}).get("internal") is not True:
            fail(variant, f"firewall-exporter joins non-internal network {net}")
    vols = fe.get("volumes") or []
    want = FIREWALL_METRICS_DIR
    if variant == "dev":
        # The desktop has no host firewall; dev must not read (or create) production's path.
        if any(v.get("source") == want for v in vols):
            fail(variant, f"firewall-exporter mounts production's {want} in dev")
    elif [(v.get("source"), v.get("target"), bool(v.get("read_only"))) for v in vols] != [(want, "/textfile", True)]:
        fail(variant, f"firewall-exporter must mount only {want} at /textfile, read-only; got {vols}")
    if fe.get("command") != ["--collector.disable-defaults", "--collector.textfile",
                             "--collector.textfile.directory=/textfile"]:
        fail(variant, f"firewall-exporter command is {fe.get('command')}, want the textfile collector only")
    for name in ("node-exporter", "firewall-exporter"):
        for v in (services.get(name) or {}).get("volumes") or []:
            if str(v.get("source", "")).rstrip("/") in FORBIDDEN_SOURCES or v.get("source") == "/":
                fail(variant, f"{name} mounts {v.get('source')}")
    for v in (services.get("node-exporter") or {}).get("volumes") or []:
        if v.get("source") == want:
            fail(variant, f"node-exporter mounts {want}: the firewall status must come from its own job")


def check_firewall_scrape():
    """prometheus.yml scrapes firewall-exporter as job host-firewall and drops any
    intermission_firewall_* series from the node job (a forged file there)."""
    with open(os.path.join(DEPLOY, "monitoring", "prometheus.yml")) as f:
        text = f.read()
    jobs = re.split(r"\n  - job_name: ", text)
    by_name = {j.split("\n", 1)[0].strip(): j for j in jobs[1:]}
    fw = by_name.get("host-firewall", "")
    if '"firewall-exporter:9100"' not in fw:
        errors.append("[prometheus] no job host-firewall scraping firewall-exporter:9100")
    if "honor_labels" in text:
        errors.append("[prometheus] honor_labels is set: a target could then claim job=\"host-firewall\"")
    # No relabelling or static label may set job: only job_name does.
    if re.search(r"target_label:\s*['\"]?job\b", text) or re.search(r"^\s+(-\s+)?job:", text, re.M) \
            or re.search(r"labels:\s*\{[^}]*\bjob\s*:", text):
        errors.append("[prometheus] a relabel or static label sets job: only job_name may")
    node = by_name.get("node", "")
    if not re.search(r"metric_relabel_configs:\s*\n\s*- source_labels: \[__name__\]\s*\n\s*regex: intermission_firewall_\.\*\s*\n\s*action: drop", node):
        errors.append("[prometheus] the node job does not drop intermission_firewall_.* (metric_relabel_configs)")
    if FIREWALL_METRICS_DIR != firewall_metrics_dir_in_script():
        errors.append(f"[firewall.sh] METRICS_DIR default is {firewall_metrics_dir_in_script()}, "
                      f"want {FIREWALL_METRICS_DIR} (the path compose mounts)")


def check_alert_rule_format():
    """Every alerting rule in deploy/alerts/*.yml is written `- alert: Name` on a line of its own,
    with a plain name: release.sh (lib.sh rule_file_alerts) reads the names that way to check
    that Prometheus runs this commit's rules, so a rule written another way would make every
    release report monitoring as stale."""
    plain = re.compile(r"^\s*-\s+alert:\s+[A-Za-z_][A-Za-z0-9_]*\s*$")
    key = re.compile(r"^\s*(-\s*)?['\"]?alert['\"]?\s*:")
    alerts_dir = os.path.join(DEPLOY, "alerts")
    found = 0
    for name in sorted(os.listdir(alerts_dir)):
        if not name.endswith(".yml"):
            continue
        with open(os.path.join(alerts_dir, name)) as f:
            for n, line in enumerate(f, 1):
                if key.match(line):
                    found += 1
                    if not plain.match(line.rstrip("\n")):
                        errors.append(f"[alerts/{name}:{n}] write alerting rules as `- alert: Name` "
                                      f"(a plain name, nothing else on the line): {line.strip()}")
                elif re.search(r"[{,]\s*['\"]?alert['\"]?\s*:", line) and not line.lstrip().startswith("#"):
                    errors.append(f"[alerts/{name}:{n}] flow-style alerting rule: write it as `- alert: Name`")
    if found == 0:
        errors.append("[alerts] no alerting rules found in deploy/alerts/*.yml")


# Run on every rendered variant, each as check(variant, cfg).
CHECKS = [check_image_pins, check_checkout_binds, check_known_checkout_bind, check_pull_policy,
          check_no_build,
          check_top_level_binds, check_monitoring_networks, check_egress, check_alerting]
# Run once, before the variants.
PRE_CHECKS = [checkout_bind_canary, check_raw_compose_files, check_all_profiles_rendered]


def main():
    configs = {}
    for pre in PRE_CHECKS:
        pre()
    for variant, (overlays, profiles) in VARIANTS.items():
        cfg = compose_config(overlays, profiles)
        services = cfg["services"]
        for check in CHECKS:
            check(variant, cfg)
        for name, svc in services.items():
            check_service(variant, name, svc, cfg.get("networks") or {})
        for name, p in published(cfg):
            if p.get("host_ip") != "127.0.0.1":
                fail(variant, f"{name}: port {p} is not bound to 127.0.0.1")
        backend = (cfg.get("networks") or {}).get("backend") or {}
        if "api" in services and backend.get("internal") is not True:
            fail(variant, "network backend must be internal")
        if variant == "default":
            ports = [(n, p.get("host_ip"), str(p.get("published")), p.get("target")) for n, p in published(cfg)]
            if ports != [("caddy", "127.0.0.1", "8080", 8080)]:
                fail(variant, f"published ports are {ports}, want only caddy 127.0.0.1:8080->8080")
            if set(services) != {"caddy", "api", "model"}:
                fail(variant, f"default services are {sorted(services)}, want caddy, api, model")
        if variant == "monitoring":
            # Alerting runs with `--profile monitoring`; Grafana (dashboards only, ~100 MB on a
            # 4 GB host) needs its own profile.
            want = {"caddy", "api", "model", "prometheus", "node-exporter", "firewall-exporter",
                    "alertmanager"}
            if set(services) != want:
                fail(variant, f"services are {sorted(services)}, want {sorted(want)}")
        configs[variant] = cfg
        print(f"checked {variant}: {len(services)} services: {', '.join(sorted(services))}")

    check_dev_isolated(configs["all-profiles"], configs["dev"])
    check_firewall_scrape()
    check_alert_rule_format()

    if errors:
        print("\nFAIL", file=sys.stderr)
        for e in errors:
            print("  " + e, file=sys.stderr)
        return 1
    print("PASS: compose hardening and port checks")
    return 0


if __name__ == "__main__":
    sys.exit(main())
