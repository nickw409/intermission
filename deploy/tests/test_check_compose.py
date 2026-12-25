#!/usr/bin/env python3
"""Tests for the compose gate itself (deploy/tests/check_compose.py), without docker compose.

Feeds hand-built `docker compose config` dicts and file texts to the image, bind, pull-policy,
build, profile and raw-YAML checks, and asserts what each one reports. A weaker checker (a
loose digest pattern, a prefix match for our images or the data tree, a missing bind accepted,
a check dropped from main) fails here.

Usage: python3 deploy/tests/test_check_compose.py
"""
import contextlib
import importlib.util
import io
import os
import sys
import tempfile
import unittest

sys.dont_write_bytecode = True  # no __pycache__ in deploy/tests

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("check_compose", os.path.join(HERE, "check_compose.py"))
cc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cc)

REPO = cc.REPO
OWN = {f"intermission-{n}" for n in ("api", "model", "train", "web", "backup")}
SHA = "a" * 64
TAG = cc.TAG_SENTINEL


def errors_of(fn, *args, **kwargs):
    cc.errors.clear()
    fn(*args, **kwargs)
    out = list(cc.errors)
    cc.errors.clear()
    return out


def svc_cfg(**services):
    return {"services": services}


def image_errors(img, own=OWN):
    return errors_of(cc.check_image_pins, "t", svc_cfg(s={"image": img}), own)


def bind(source, read_only=True, opts=None, with_opts=True, target="/t"):
    v = {"type": "bind", "source": source, "target": target}
    if read_only:
        v["read_only"] = True
    if with_opts:
        v["bind"] = {} if opts is None else opts
    return v


def bind_errors(*volumes):
    return errors_of(cc.check_checkout_binds, "t", svc_cfg(s={"volumes": list(volumes)}))


class ImagePins(unittest.TestCase):
    def test_digest_pinned_third_party_passes(self):
        for img in (f"prom/prometheus:v3.17.0-distroless@sha256:{SHA}",
                    f"prom/prometheus@sha256:{SHA}",
                    f"ghcr.io/org/tool:1.2@sha256:{SHA}",
                    f"registry.example:5000/a/b:v1@sha256:{SHA}"):
            self.assertEqual(image_errors(img), [], img)

    def test_bad_digests_fail(self):
        for img in (f"prom/prometheus:v3@sha256:{'a' * 63}",
                    f"prom/prometheus:v3@sha256:{'a' * 65}",
                    f"prom/prometheus:v3@sha256:{'A' * 64}",
                    f"prom/prometheus:v3@sha512:{'a' * 128}",
                    f"prom/prometheus:v3@sha256:{SHA}x",
                    f"prom/prometheus:v3@sha256:{SHA} ",
                    f"prom/prometheus:v3@sha256:{SHA}@sha256:{SHA}",
                    "prom/prometheus:v3",
                    "prom/prometheus"):
            self.assertTrue(image_errors(img), img)

    def test_own_images(self):
        for n in OWN:
            self.assertEqual(image_errors(f"{n}:{TAG}"), [], n)
        for img in ("intermission-api", "intermission-api:latest", f"intermission-api:{TAG}-x",
                    f"intermission-api:x{TAG}", f"ghcr.io/evil/intermission-api:{TAG}",
                    f"docker.io/library/intermission-api:{TAG}", f"intermission-apix:{TAG}",
                    f"intermission-api-evil:{TAG}", f"xintermission-api:{TAG}",
                    f"intermission-prometheus:{TAG}", f"Intermission-api:{TAG}"):
            self.assertTrue(image_errors(img), img)

    def test_empty_own_set_fails(self):
        self.assertTrue(image_errors(f"intermission-api:{TAG}", own=set()))
        self.assertTrue(image_errors(f"prom/prometheus@sha256:{SHA}", own=set()))

    def test_missing_image_fails(self):
        self.assertTrue(errors_of(cc.check_image_pins, "t", svc_cfg(s={}), OWN))


class CheckoutBinds(unittest.TestCase):
    def j(self, *p):
        return os.path.join(REPO, *p)

    def test_classification(self):
        ok_bind = dict(opts=None)
        bad = bind  # short syntax as compose renders it
        for src in (self.j("data", "x"), self.j("data"), self.j("data", "dev", "ops"), "/srv/elsewhere",
                    "/run/intermission-firewall-metrics"):
            self.assertEqual(bind_errors(bad(src, read_only=False, opts={"create_host_path": True})), [], src)
        sibling = REPO + "-sibling"  # a checkout path is a path under REPO, not a string prefix
        self.assertEqual(bind_errors(bind(os.path.join(sibling, "deploy", "x"), with_opts=False)), [])
        for src in (self.j("data-evil"), self.j("data-evil", "x"), self.j("deploy", "data", "x"),
                    self.j("configs"), REPO, self.j("deploy", "Caddyfile"), self.j("web", "dist"),
                    self.j("data", "..", "deploy", "x")):
            self.assertTrue(bind_errors(bad(src, opts={"create_host_path": True})), src)
            self.assertEqual(bind_errors(bind(src, **ok_bind)), [], src)

    def test_bind_shapes(self):
        src = self.j("deploy", "monitoring", "prometheus.yml")
        self.assertEqual(bind_errors(bind(src)), [])
        self.assertEqual(bind_errors(bind(src, opts={"propagation": "rprivate"})), [])
        self.assertTrue(bind_errors(bind(src, with_opts=False)), "no bind mapping")
        self.assertTrue(bind_errors(bind(src, opts={"create_host_path": True})), "create_host_path true")
        self.assertTrue(bind_errors(bind(src, read_only=False)), "not read-only")
        self.assertTrue(bind_errors(bind(src, opts="")), "bind not a mapping")

    def test_volumes_and_tmpfs_ignored(self):
        self.assertEqual(bind_errors({"type": "volume", "source": "x", "target": "/x"}), [])

    def test_returns_checked_binds(self):
        cc.errors.clear()
        cfg = svc_cfg(prometheus={"volumes": [bind(self.j("deploy", "x"), target="/etc/x"),
                                              bind(self.j("data", "y"), target="/y")]})
        self.assertEqual(cc.check_checkout_binds("t", cfg), [("prometheus", "/etc/x")])
        cc.errors.clear()


class PullAndBuild(unittest.TestCase):
    def test_own_images_need_pull_policy_never(self):
        img = f"intermission-api:{TAG}"
        self.assertEqual(errors_of(cc.check_pull_policy, "t", svc_cfg(a={"image": img, "pull_policy": "never"}), OWN), [])
        for pp in (None, "missing", "always", "if_not_present", "build"):
            s = {"image": img}
            if pp:
                s["pull_policy"] = pp
            self.assertTrue(errors_of(cc.check_pull_policy, "t", svc_cfg(a=s), OWN), pp)
        third = {"image": f"prom/prometheus@sha256:{SHA}"}
        self.assertEqual(errors_of(cc.check_pull_policy, "t", svc_cfg(p=third), OWN), [])

    def test_build_forbidden(self):
        self.assertTrue(errors_of(cc.check_no_build, "t", svc_cfg(a={"image": "x", "build": {"context": "."}})))
        self.assertEqual(errors_of(cc.check_no_build, "t", svc_cfg(a={"image": "x"})), [])


class TopLevel(unittest.TestCase):
    def test_bind_volume_driver_opts(self):
        cfg = {"services": {}, "volumes": {"v": {"driver_opts": {"type": "none", "o": "bind", "device": "/x"}}}}
        self.assertTrue(errors_of(cc.check_top_level_binds, "t", cfg))
        cfg = {"services": {}, "volumes": {"v": {"driver_opts": {"o": "rbind,ro"}}}}
        self.assertTrue(errors_of(cc.check_top_level_binds, "t", cfg))
        cfg = {"services": {}, "volumes": {"v": {"name": "v"}, "w": None}}
        self.assertEqual(errors_of(cc.check_top_level_binds, "t", cfg), [])

    def test_file_configs_and_secrets(self):
        for kind in ("configs", "secrets"):
            cfg = {"services": {}, kind: {"c": {"file": "/repo/deploy/x"}}}
            self.assertTrue(errors_of(cc.check_top_level_binds, "t", cfg), kind)


class RawImages(unittest.TestCase):
    def raw(self, text):
        return errors_of(cc.check_raw_images, "compose.yaml", text, OWN)

    def test_own_literal(self):
        self.assertEqual(self.raw("services:\n  api:\n    image: intermission-api:${TAG:?set TAG}\n"
                                  "  web:\n    image: \"intermission-web:${TAG}\" # c\n"), [])
        for line in ("image: intermission-api:${TAG_X}", "image: intermission-api:${OTHER}",
                     "image: intermission-api:latest", "image: intermission-api:${TAG}x",
                     "image: ${REG}/intermission-api:${TAG}", "image: intermission-${N}:${TAG}",
                     "image: intermission-apix:${TAG}", "image: intermission-api:${TAG:-latest}"):
            self.assertTrue(self.raw(f"services:\n  a:\n    {line}\n"), line)

    def test_third_party_no_variables(self):
        self.assertEqual(self.raw(f"    image: prom/prometheus:v3@sha256:{SHA}\n"), [])
        self.assertTrue(self.raw("    image: prom/prometheus:${PROM_TAG}\n"))
        self.assertTrue(self.raw(f"    image: $REG/prometheus@sha256:{SHA}\n"))

    def test_flow_style_image_fails(self):
        self.assertTrue(self.raw("services: {a: {image: prom/x}}\n"))

    def test_block_scalars_aliases_and_empty_fail(self):
        for line in ("image: >-\n      prom/x:${T}", "image: |\n      prom/x", "image: *img",
                     "image: &img prom/x", "image:", "image: ''", "image: !!str prom/x",
                     "image: \"\""):
            self.assertTrue(self.raw(f"services:\n  a:\n    {line}\n"), line)

    def test_comment_ignored(self):
        self.assertEqual(self.raw("# image: ${ANY}\n"), [])


class Profiles(unittest.TestCase):
    def test_missing_profile_fails(self):
        variants = {"a": ([], ["jobs"]), "b": (["o.yaml"], ["jobs", "x"])}
        avail = {(): {"jobs", "monitoring"}, ("o.yaml",): {"jobs", "x"}}
        e = errors_of(cc.check_profile_coverage, variants, avail)
        self.assertTrue(any("monitoring" in x for x in e), e)
        avail = {(): {"jobs"}, ("o.yaml",): {"jobs", "x"}}
        self.assertEqual(errors_of(cc.check_profile_coverage, variants, avail), [])


class Wiring(unittest.TestCase):
    def test_variants(self):
        overlays = {tuple(o) for o, _ in cc.VARIANTS.values()}
        self.assertIn(("compose.dev.yaml",), overlays)
        self.assertIn(("compose.drill.yaml",), overlays)
        self.assertIn((), overlays)
        self.assertIn("all-profiles", cc.VARIANTS)

    def test_check_lists(self):
        for fn in (cc.check_image_pins, cc.check_checkout_binds, cc.check_known_checkout_bind,
                   cc.check_pull_policy, cc.check_no_build, cc.check_top_level_binds):
            self.assertIn(fn, cc.CHECKS, fn.__name__)
        for fn in (cc.checkout_bind_canary, cc.check_raw_compose_files, cc.check_all_profiles_rendered):
            self.assertIn(fn, cc.PRE_CHECKS, fn.__name__)

    def run_main(self, checks, pre_checks):
        saved = (cc.CHECKS, cc.PRE_CHECKS, cc.compose_config)
        cc.CHECKS, cc.PRE_CHECKS = checks, pre_checks
        cc.compose_config = lambda overlays, profiles: {"services": {}}
        cc.errors.clear()
        try:
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                return cc.main()
        finally:
            cc.CHECKS, cc.PRE_CHECKS, cc.compose_config = saved
            cc.errors.clear()

    def test_main_runs_every_check_on_every_variant(self):
        calls = []

        def recorder(fn):
            return lambda variant, cfg: calls.append((fn.__name__, variant))

        def pre(fn):
            return lambda: calls.append((fn.__name__, None))

        self.run_main([recorder(f) for f in cc.CHECKS], [pre(f) for f in cc.PRE_CHECKS])
        for f in cc.CHECKS:
            for v in cc.VARIANTS:
                self.assertIn((f.__name__, v), calls)
        for f in cc.PRE_CHECKS:
            self.assertEqual(calls.count((f.__name__, None)), 1, f.__name__)

    def test_main_fails_on_a_check_error(self):
        def bad(variant, cfg):
            cc.fail(variant, "boom")
        self.assertEqual(self.run_main([bad], []), 1)
        self.assertEqual(self.run_main([], [lambda: cc.errors.append("[x] boom")]), 1)

    def test_minimal_env(self):
        env = cc.minimal_env({"PATH": "/bin", "HOME": "/h", "DOCKER_HOST": "unix:///x",
                              "TAG": "evil", "RECS_DATA_DIR": "/evil", "COMPOSE_FILE": "x"})
        self.assertEqual(env, {"PATH": "/bin", "HOME": "/h", "DOCKER_HOST": "unix:///x",
                               "TAG": cc.TAG_SENTINEL})

    def test_compose_failure_shows_command_and_stderr(self):
        err = io.StringIO()
        with contextlib.redirect_stderr(err), self.assertRaises(SystemExit) as e:
            cc.run_compose(["sh", "-c", "printf 'compose-%s-this' said >&2; exit 3", "probe-arg"])
        self.assertNotEqual(e.exception.code, 0)
        self.assertIn("compose-said-this", err.getvalue())  # stderr, not the command line
        self.assertIn("probe-arg", err.getvalue())
        self.assertEqual(cc.run_compose(["sh", "-c", "echo ok"]), "ok\n")


def canary_cfg(short_creates=True, nobind_has_opts=False, long_creates=False, drop=None, outside=False):
    """A rendered canary config, as docker compose would emit it (or a broken one)."""
    probe = os.path.join("/elsewhere" if outside else cc.DEPLOY, "canary-missing-path")
    vols = [
        {"type": "bind", "source": probe + "-short", "target": "/short", "read_only": True,
         "bind": {"create_host_path": True} if short_creates else {}},
        dict({"type": "bind", "source": probe + "-nobind", "target": "/nobind", "read_only": True},
             **({"bind": {}} if nobind_has_opts else {})),
        {"type": "bind", "source": probe + "-long", "target": "/long", "read_only": True,
         "bind": {"create_host_path": True} if long_creates else {}},
    ]
    vols = [v for v in vols if v["target"] != drop]
    return {"services": {"canary": {"image": "x", "volumes": vols}}}


class Canary(unittest.TestCase):
    def test_expected_rendering_passes(self):
        self.assertEqual(cc.evaluate_canary(canary_cfg()), [])

    def test_unexpected_renderings_fail(self):
        for label, cfg in (("short rendered without create_host_path", canary_cfg(short_creates=False)),
                           ("long without bind: rendered with a bind mapping", canary_cfg(nobind_has_opts=True)),
                           ("create_host_path: false rendered as true", canary_cfg(long_creates=True)),
                           ("a bind missing", canary_cfg(drop="/long")),
                           ("paths not seen in the checkout", canary_cfg(outside=True)),
                           ("no services", {"services": {}})):
            self.assertTrue(cc.evaluate_canary(cfg), label)

    def test_canary_runs_the_evaluation(self):
        saved = cc.render_canary
        try:
            cc.render_canary = lambda: canary_cfg(long_creates=True)
            self.assertTrue(errors_of(cc.checkout_bind_canary))
            cc.render_canary = lambda: canary_cfg()
            self.assertEqual(errors_of(cc.checkout_bind_canary), [])
        finally:
            cc.render_canary = saved

    def test_canary_text_has_the_three_binds(self):
        text = cc.canary_compose_text()
        self.assertIn("-short:/short:ro", text)
        self.assertIn("create_host_path: false", text)
        self.assertEqual(text.count("type: bind"), 2)


class KnownBind(unittest.TestCase):
    def test_present(self):
        cfg = svc_cfg(prometheus={"volumes": [bind(os.path.join(REPO, "deploy", "monitoring", "prometheus.yml"),
                                                   target="/etc/prometheus/prometheus.yml")]})
        self.assertEqual(errors_of(cc.check_known_checkout_bind, "all-profiles", cfg), [])

    def test_missing_or_outside(self):
        for cfg in (svc_cfg(prometheus={"volumes": []}),
                    svc_cfg(prometheus={"volumes": [bind("/elsewhere/prometheus.yml",
                                                         target="/etc/prometheus/prometheus.yml")]}),
                    svc_cfg(grafana={"volumes": [bind(os.path.join(REPO, "deploy", "x"),
                                                      target="/etc/prometheus/prometheus.yml")]})):
            self.assertTrue(errors_of(cc.check_known_checkout_bind, "all-profiles", cfg), cfg)

    def test_other_variants_not_required(self):
        self.assertEqual(errors_of(cc.check_known_checkout_bind, "default", svc_cfg()), [])


class InCheckoutSymlinks(unittest.TestCase):
    def test_realpath_branch(self):
        with tempfile.TemporaryDirectory() as d:
            into_deploy = os.path.join(d, "deploy-link")
            into_data = os.path.join(d, "data-link")
            os.symlink(os.path.join(REPO, "deploy"), into_deploy)
            os.symlink(os.path.join(REPO, "data"), into_data)
            self.assertTrue(cc.in_checkout(os.path.join(into_deploy, "Caddyfile")))
            self.assertFalse(cc.in_checkout(os.path.join(into_data, "db")))
            self.assertFalse(cc.in_checkout(os.path.join(d, "plain")))
            self.assertTrue(bind_errors(bind(os.path.join(into_deploy, "Caddyfile"), with_opts=False)))


if __name__ == "__main__":
    unittest.main(verbosity=1)
