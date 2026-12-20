"""Exercise the plan policy from the workflow with offline plan fragments."""

import json
import subprocess
import unittest
from pathlib import Path


class Policy(unittest.TestCase):
    """Read the actual jq filter, including its input checks."""

    @classmethod
    def setUpClass(cls):
        workflow = Path(".github/workflows/standard-cd.yaml").read_text(
            encoding="utf-8"
        )
        start = workflow.index("              if .errored")
        cls.query = workflow[start : workflow.index("\n            '", start)]

    def check(self, actions, *, adopted=False, policy="vm-maintenance", existing=True, module="template_vms"):
        """Use a nested template module matching the plan JSON layout."""
        prior = {"child_modules": [{"resources": [{"mode": "managed"}]}]}
        vm = {
            "address": 'module.template_vms[0].vsphere_virtual_machine.vm["test"]',
            "module_address": f"module.{module}[0]",
            "type": "vsphere_virtual_machine",
            "index": "test",
            "change": {
                "actions": actions,
                "before": {"id": "vm-1", "power_state": "poweredOff"},
                "after": {"clone": [] if adopted else [{"template_uuid": "template"}]},
            },
        }
        plan = {
            "errored": False,
            "planned_values": {},
            "variables": {
                "template_machines": {
                    "value": {"test": {"template_name": None if adopted else "base"}}
                }
            },
            "resource_changes": [vm],
            "prior_state": {"values": {"root_module": prior if existing else {}}},
        }
        args = ["jq", "-ceS", "--arg", "policy", policy]
        for name in ("repo", "root", "key", "workflow", "commit"):
            args.extend(["--arg", name, "fixture"])
        result = subprocess.run(
            args + [self.query],
            input=json.dumps(plan),
            text=True,
            capture_output=True,
            check=False,
        )
        if result.returncode:
            raise ValueError(result.stderr)
        return json.loads(result.stdout)

    def test_missing_or_empty_state(self):
        with self.assertRaisesRegex(ValueError, "no managed state"):
            self.check(["create"], existing=False)

    def test_clone_and_adoption(self):
        self.assertEqual(self.check(["create"]), [])
        self.assertEqual(self.check(["create"], adopted=True, module="template_vms_extra"), [])
        self.assertEqual(self.check(["no-op"], adopted=True), [])
        for actions in [["create"], ["create", "delete"], ["delete", "create"]]:
            with self.assertRaisesRegex(ValueError, "adopted VM"):
                self.check(actions, adopted=True)

    def test_maintenance(self):
        for actions in [["update"], ["delete"], ["forget"], ["delete", "create"]]:
            review = self.check(actions)
            self.assertEqual(review["changes"][0]["actions"], actions)
        self.assertEqual(self.check(["update"], policy="standard"), [])

    def test_state_only(self):
        for actions in [["create"], ["delete"], ["forget"], ["update"]]:
            with self.assertRaisesRegex(ValueError, "only imports"):
                self.check(actions, policy="state-only")
        self.assertEqual(self.check(["read"], policy="state-only"), [])
        self.assertEqual(self.check(["no-op"], policy="state-only"), [])
