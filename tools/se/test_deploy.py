# SPDX-License-Identifier: MIT
"""Offline failure injection for the SE update boundary."""
import json
import unittest
from unittest.mock import Mock, patch

import deploy


class SaveGate(unittest.TestCase):
    def setUp(self):
        self.dev = Mock()
        self.dev.pid.return_value = 12
        self.dev.run.return_value = (0, '', '')
        self.dev.sudo.return_value = (0, '', '')
        self.dev.cat.return_value = '{"generation":3}'
        self.runlog = Mock(data={})
        self.old = dict(schema=2, pid=12, launch_id='L', app_state='active',
                        protected_data_available=True, save=dict(state='committed', generation=2))
        self.new = dict(self.old, app_state='background', save=dict(state='committed', generation=3))

    def attempt(self, states):
        def poll(fn, *_):
            for i in range(2):
                value = fn()
                if value:
                    return value
            raise deploy.DeployError('timeout')
        with patch.object(deploy, 'data_container', return_value='/app'), \
             patch.object(deploy, 'read_status', side_effect=states), \
             patch.object(deploy, 'wait_for', side_effect=poll):
            deploy.stop_running_app(self.dev, self.runlog)

    def test_never_stop_unverified_guest(self):
        for bad in [dict(self.new, pid=11), dict(self.new, launch_id='prior'),
                    dict(self.new, save=dict(state='failed')), None,
                    dict(self.old, app_state='background'), dict(self.new, save=dict(state='none'))]:
            with self.subTest(status=bad), self.assertRaises(deploy.DeployError):
                self.attempt([self.old,bad,bad])
            self.dev.sudo.assert_not_called()

    def test_recheck_before_stop(self):
        with self.assertRaises(deploy.DeployError):
            self.attempt([self.old,self.new,self.old])
        self.dev.sudo.assert_not_called()

    def test_wrong_manifest(self):
        self.dev.cat.return_value = '{"generation":2}'
        with self.assertRaises(deploy.DeployError):
            self.attempt([self.old,self.new])
        self.dev.sudo.assert_not_called()

    def test_verified(self):
        self.dev.pid.side_effect = [12,12,0]
        self.attempt([self.old,self.new,self.new])
        self.dev.sudo.assert_called_once()

    def test_ipc_repeated_step(self):
        self.dev.cat.side_effect = lambda path: json.dumps(dict(request_id=path.split('/')[-1][:-5]))
        a,b = [deploy.ipc_request(self.dev,'/ipc',1,'ping') for _ in range(2)]
        self.assertNotEqual(a,b)
        self.dev.cat.side_effect = None
        self.dev.cat.return_value = json.dumps(a)
        with self.assertRaises(deploy.DeployError):
            deploy.ipc_request(self.dev,'/ipc',1,'ping')


if __name__ == '__main__':
    unittest.main()
