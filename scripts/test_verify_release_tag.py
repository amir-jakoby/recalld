"""Offline fixtures for GitHub release verification. No GitHub account or keys needed."""

import subprocess
import unittest
from unittest.mock import patch

import verify_release_tag as release


NAME = "v1.2.3"
OID = "a" * 40
COMMIT = "b" * 40
PRIMARY = "C" * 40
SIGNER = "D" * 40
EMAIL = "42+publisher@users.noreply.github.com"


class GitHubTagTests(unittest.TestCase):
    def setUp(self):
        self.ref = {"ref": "refs/tags/" + NAME, "object": {"type": "tag", "sha": OID}}
        self.tag = {
            "sha": OID, "tag": NAME,
            "object": {"type": "commit", "sha": COMMIT},
            "verification": {"verified": True, "reason": "valid"},
        }
        self.routes = {
            "repos/owner/repo/git/ref/tags/" + NAME: self.ref,
            "repos/owner/repo/git/tags/" + OID: self.tag,
        }

    def check(self, expected=None):
        with patch.object(release, "api", side_effect=self.routes.__getitem__):
            return release.check_github("owner/repo", NAME, COMMIT, expected)

    def test_pins_the_tag_object_separately_from_the_build_commit(self):
        self.assertEqual(self.check(), OID)
        self.assertEqual(self.check(OID), OID)
        for changed in ("", COMMIT):
            with self.assertRaisesRegex(ValueError, "changed"):
                self.check(changed)

    def test_local_signature_alone_cannot_override_github_bad_email(self):
        self.tag["verification"] = {"verified": False, "reason": "bad_email"}
        with self.assertRaisesRegex(ValueError, "bad_email"):
            self.check()

    def test_requires_explicit_success_and_valid_reason(self):
        for response in ({}, {"verified": True}, {"verified": False, "reason": "valid"},
                         {"verified": "true", "reason": "valid"},
                         {"verified": True, "reason": "unknown_key"}):
            self.tag["verification"] = response
            with self.subTest(response=response), self.assertRaises(ValueError):
                self.check()

    def test_rejects_lightweight_nested_renamed_or_misdirected_tags(self):
        for obj, field, value in (
            (self.ref, "ref", "refs/heads/" + NAME),
            (self.ref["object"], "type", "commit"),
            (self.tag, "tag", "v1.2.4"),
            (self.tag, "sha", COMMIT),
            (self.tag["object"], "type", "tag"),
            (self.tag["object"], "sha", OID),
        ):
            with self.subTest(field=field), patch.dict(obj, {field: value}), self.assertRaises(ValueError):
                self.check()

    def test_invalid_name_never_reaches_api(self):
        with patch.object(release, "api") as api:
            for name in ("refs/tags/v1.2.3", "v1.2.3\nBAD=value", "v1.2.3/other", "v1.2.3?"):
                with self.assertRaises(ValueError):
                    release.check_github("owner/repo", name, COMMIT)
            api.assert_not_called()


class LocalTagTests(unittest.TestCase):
    def setUp(self):
        self.key = {
            "key_id": PRIMARY[-16:], "can_sign": False, "revoked": False,
            "subkeys": [{"key_id": SIGNER[-16:], "can_sign": True, "revoked": False}],
            "emails": [{"email": EMAIL, "verified": True}],
        }

    def check(self, status=0):
        tag = "\0".join(("tag", OID, NAME, "commit", EMAIL))
        signature = f"[GNUPG:] VALIDSIG {SIGNER} 2026-01-01 1 0 4 0 1 10 00 {PRIMARY}\n"
        result = subprocess.CompletedProcess([], status, stderr=signature)
        with patch.object(subprocess, "check_output", return_value=tag), \
             patch.object(subprocess, "run", return_value=result), \
             patch.object(release, "api", side_effect=[{"login": "publisher"}, [[], [self.key]]]):
            return release.check_local(NAME)

    def test_subkey_inherits_primary_verified_email(self):
        self.assertEqual(self.check(), OID)

    def test_wrong_or_unverified_identity_fails_even_when_git_accepts_tag(self):
        for email, verified in (("other@example.com", True), (EMAIL, False)):
            self.key["emails"] = [{"email": email, "verified": verified}]
            with self.assertRaisesRegex(ValueError, "Tagger email"):
                self.check()

    def test_rejects_invalid_signature_or_missing_signing_subkey(self):
        with self.assertRaisesRegex(ValueError, "verification failed"):
            self.check(status=1)
        self.key["subkeys"] = []
        with self.assertRaisesRegex(ValueError, "subkey"):
            self.check()


class PrePushTests(unittest.TestCase):
    def test_branches_non_release_tags_and_deletions_do_not_contact_github(self):
        with patch.object(release, "check_local") as check:
            release.pre_push([
                f"HEAD {COMMIT} refs/heads/{NAME} {'0' * 40}",
                f"HEAD {COMMIT} refs/tags/snapshot {'0' * 40}",
                f"(delete) {'0' * 40} refs/tags/{NAME} {OID}",
            ])
            check.assert_not_called()

    def test_checks_remote_name_and_actual_pushed_object(self):
        with patch.object(release, "check_local", return_value=OID) as check:
            release.pre_push([f"{OID} {OID} refs/tags/{NAME} {'0' * 40}"])
            check.assert_called_once_with(NAME)
            with self.assertRaisesRegex(ValueError, "differs"):
                release.pre_push([f"HEAD {COMMIT} refs/tags/{NAME} {'0' * 40}"])


if __name__ == "__main__":
    unittest.main()
