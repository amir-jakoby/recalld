#!/usr/bin/env python3
"""Check a local OpenPGP tag before push or the exact tag GitHub will release."""

import argparse
import json
import re
import subprocess
import sys
from pathlib import Path


def require(condition, message):
    if not condition:
        raise ValueError(message)


def api(path, *options):
    return json.loads(subprocess.check_output(["gh", "api", path, *options]))


def check_name(name):
    require(re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+(?:[-+][a-zA-Z0-9.+-]+)?", name),
            "Expected a version tag such as v1.2.3 or v1.2.3-rc.1")


def check_github(repo, name, commit, expected_tag=None):
    """Only a verified annotated tag directly naming this build's commit can ship."""
    check_name(name)
    require(re.fullmatch(r"[\w.-]+/[\w.-]+", repo), "Invalid repository")
    require(re.fullmatch(r"[0-9a-f]{40}", commit), "Expected the full release commit SHA")
    base = f"repos/{repo}/git"
    ref = api(f"{base}/ref/tags/{name}")
    require(ref["ref"] == f"refs/tags/{name}" and ref["object"]["type"] == "tag",
            "Release requires an annotated tag, not a branch or lightweight tag")
    oid = ref["object"]["sha"]
    require(re.fullmatch(r"[0-9a-f]{40}", oid), "Invalid tag object ID")
    require(expected_tag is None or oid == expected_tag, "Tag object changed during the build")

    tag = api(f"{base}/tags/{oid}")
    require(tag["sha"] == oid and tag["tag"] == name, "Tag identity does not match the ref")
    require(tag["object"]["type"] == "commit" and tag["object"]["sha"] == commit,
            "Release tag must point directly to the build commit")
    verification = tag["verification"]
    reason = verification.get("reason")
    require(verification.get("verified") is True and reason == "valid",
            f"GitHub did not verify {name} ({reason}). Check the tagger email and signing key.")
    return oid


def check_local(name):
    """Catch mismatches between the actual tag signature and GitHub's public key metadata."""
    check_name(name)
    fields = "%00".join(f"%({field})" for field in
                        ("objecttype", "objectname", "tag", "type", "taggeremail:trim"))
    info = subprocess.check_output(
        ["git", "for-each-ref", f"--format={fields}", f"refs/tags/{name}"], text=True
    ).splitlines()
    require(len(info) == 1, "Expected exactly one local release tag")
    kind, oid, signed_name, target, email = info[0].split("\0")
    require(kind == "tag" and signed_name == name and target == "commit" and email,
            "Expected a signed annotated tag directly on a commit")
    result = subprocess.run(["git", "verify-tag", "--raw", oid], capture_output=True, text=True)
    signatures = [line.split() for line in result.stderr.splitlines()
                  if line.startswith("[GNUPG:] VALIDSIG ")]
    invalid = re.search(r"^\[GNUPG:\] (EXPKEYSIG|EXPSIG|REVKEYSIG) ", result.stderr, re.MULTILINE)
    require(result.returncode == 0 and len(signatures) == 1 and not invalid,
            "Local OpenPGP tag verification failed")
    # VALIDSIG reports the actual signer first, then the primary key at the end.
    signer, primary = signatures[0][2], signatures[0][-1]
    login = api("user")["login"]
    pages = api(f"users/{login}/gpg_keys", "--paginate", "--slurp")
    for page in pages:
        for key in page:
            if key["key_id"] != primary[-16:] or key["revoked"]:
                continue
            require(any(k["key_id"] == signer[-16:] and k["can_sign"] and not k["revoked"]
                        for k in [key, *key["subkeys"]]),
                    "GitHub does not have the signing key or subkey")
            require(any(e["email"] == email and e["verified"] is True for e in key["emails"]),
                    "Tagger email is not a verified identity on GitHub's copy of the signing key. "
                    "Update the public key before pushing.")
            return oid
    raise ValueError("The signing key is not registered on the active GitHub account")


def pre_push(lines):
    """When installed as a hook, check only outgoing release tags, including refspecs."""
    for line in lines:
        _, oid, ref, _ = line.split()
        if oid.strip("0") and re.fullmatch(r"refs/tags/v[0-9]+\.[0-9]+\.[0-9]+.*", ref):
            name = ref[len("refs/tags/"):]
            require(oid == check_local(name), "Pushed object differs from the checked release tag")


def main():
    if Path(sys.argv[0]).name == "pre-push":
        pre_push(sys.stdin)
        return

    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="mode", required=True)
    local = commands.add_parser("local", help="check a signed tag before push")
    local.add_argument("tag")
    github = commands.add_parser("github", help="require GitHub verification before release")
    github.add_argument("repo")
    github.add_argument("tag")
    github.add_argument("commit")
    github.add_argument("--expected-tag", help="require the same annotated tag object as before")
    args = parser.parse_args()
    if args.mode == "local":
        oid = check_local(args.tag)
    else:
        oid = check_github(args.repo, args.tag, args.commit, args.expected_tag)
    print(oid)


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, TypeError, IndexError, OSError, subprocess.CalledProcessError) as error:
        sys.exit(f"Release tag check failed: {error}")
