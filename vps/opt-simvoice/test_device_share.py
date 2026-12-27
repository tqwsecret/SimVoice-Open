"""板子共享（2026-12-15）：被共享的账号能看、能用（短信 / 通话记录、发短信、拨号、来电振铃），不能管理；
机主变了（转让 / 解绑）共享自动失效。"""
import json
import tempfile
import unittest
from unittest import mock

import server
import test_isolation
import voice_agi


class DeviceShareTest(unittest.TestCase):
    # 复用隔离测试的临时库和请求辅助（不在模块里绑定那个类名，免得把它的用例再跑一遍）。
    setUp = test_isolation.IsolationTest.setUp
    tearDown = test_isolation.IsolationTest.tearDown
    call = test_isolation.IsolationTest.call

    def register(self, email):
        code, body = self.call("auth/register", {"email": email, "password": "password123"}, token="")
        self.assertEqual(code, 201)
        return body["token"]

    def user_id(self, email):
        with server.connect(self.path) as db:
            return db.execute("SELECT id FROM users WHERE email=?", (email,)).fetchone()[0]

    def share_to_demo(self):
        demo = self.register("demo@example.com")
        with server.connect(self.path) as db:
            self.assertTrue(server.share_device(db, self.device2_id, self.user_id("demo@example.com")))
            db.commit()
        return demo

    def test_shared_device_visible_and_usable_not_manageable(self):
        demo = self.share_to_demo()
        self.assertEqual(self.call("device/poll", {"ready": True}, token=self.device2_token)[0], 200)
        self.assertEqual(self.call("device/incoming", {"id": "u2:1", "number": "+15551234567", "body": "hello"},
                                   token=self.device2_token)[0], 200)

        items = self.call("devices", token=demo)[1]["items"]
        self.assertEqual([(d["id"], d["shared"]) for d in items], [(self.device2_id, True)])
        self.assertFalse(self.call("devices", token=self.user2)[1]["items"][0]["shared"])
        self.assertTrue(self.call("status", token=demo)[1]["device_connected"])

        # 短信：列表和增量同步都能看到机主板子上的短信
        self.assertEqual(len(self.call("messages", token=demo)[1]), 1)
        self.assertEqual(len(self.call("sync?after=0", token=demo)[1]["items"]), 1)
        # 能用这张卡发短信，短信记在机主名下
        code, _ = self.call("messages", {"id": "22222222-2222-4222-8222-222222222222", "number": "+15551234567",
                                         "body": "hi", "device_id": self.device2_id}, token=demo)
        self.assertEqual(code, 201)
        with server.connect(self.path) as db:
            owner = db.execute("SELECT owner_id FROM messages WHERE id='22222222-2222-4222-8222-222222222222'").fetchone()[0]
        self.assertEqual(owner, self.user_id("user2@example.com"))

        # 通话记录与「这通电话还在不在响」
        self.assertEqual(self.call("device/call", {"id": "u2:call:1", "number": "+15551234567", "state": "ringing"},
                                   token=self.device2_token)[0], 200)
        calls = self.call("calls?after=0", token=demo)[1]["items"]
        self.assertEqual(len(calls), 1)
        self.assertEqual(self.call("calls/state?id=" + calls[0]["id"], token=demo)[1]["state"], "ringing")

        # 被共享的人删通话记录：删不掉，也不能把机主的同步记录弄没
        self.call("device/call", {"id": "u2:call:1", "number": "+15551234567", "state": "missed"}, token=self.device2_token)
        self.assertEqual(self.call("calls/delete", {"id": calls[0]["id"]}, token=demo)[1]["deleted"], 0)
        self.assertEqual(len(self.call("calls?after=0", token=self.user2)[1]["items"]), 2)

        # 不能管理：切线路、测速、看日志一律当不存在
        self.assertEqual(self.call("devices/%d/route" % self.device2_id, {"route": "us1"}, token=demo)[0], 404)
        self.assertEqual(self.call("devices/%d/route-test" % self.device2_id, {}, token=demo)[0], 404)

        # 没共享的人照样看不到
        other = self.register("other@example.com")
        self.assertEqual(self.call("devices", token=other)[1]["items"], [])
        self.assertEqual(self.call("messages", token=other)[1], [])

    def test_new_sms_notifies_owner_and_shared(self):
        self.share_to_demo()
        with mock.patch.object(server, "notify_push") as push:
            self.call("device/incoming", {"id": "u2:9", "number": "+15551234567", "body": "hello"}, token=self.device2_token)
        self.assertEqual(sorted(c.args[2] for c in push.call_args_list),
                         sorted([self.user_id("user2@example.com"), self.user_id("demo@example.com")]))

    def test_owner_change_ends_share(self):
        demo = self.share_to_demo()
        with server.connect(self.path) as db:
            self.assertEqual(server.share_users(db, self.device2_id), [self.user_id("demo@example.com")])
            db.execute("UPDATE device SET owner_id=1 WHERE id=?", (self.device2_id,))   # 转让给管理员
            db.commit()
            self.assertEqual(server.share_users(db, self.device2_id), [])
            self.assertNotIn(str(self.device2_id), server._policy_data(db)["shares"])
        self.assertEqual(self.call("devices", token=demo)[1]["items"], [])

    def test_cannot_share_to_owner(self):
        with server.connect(self.path) as db:
            with self.assertRaises(ValueError):
                server.share_device(db, self.device2_id, self.user_id("user2@example.com"))

    def test_policy_and_agi(self):
        self.share_to_demo()
        demo_id = self.user_id("demo@example.com")
        with server.connect(self.path) as db:
            policy = server._policy_data(db)
        self.assertEqual(policy["shares"], {str(self.device2_id): [demo_id]})
        # 节点拿到的精简策略里也要有 shares（节点上的 AGI 靠它授权、振铃）
        import node_ingest
        server.write_policy(self.path, str(self.root))
        exported = node_ingest.state(str(self.root), conf_dir=self.folder.name)["policy"]
        self.assertEqual(exported["shares"], {str(self.device2_id): [demo_id]})

        seen = []
        original_command, original_policy = voice_agi.command, voice_agi.policy
        voice_agi.command = lambda value: (seen.append(value), "200 result=1")[1]
        owner_id = self.user_id("user2@example.com")
        fake = {"admin": 1, "devices": {"1": 1, "2": owner_id},
                "device_endpoints": {"2": "1101"},
                "endpoints": {"20001": {"owner": owner_id}, "30001": {"owner": demo_id}, "40001": {"owner": 99}},
                "web_endpoints": {str(owner_id): "20001", str(demo_id): "30001"},
                "shares": {"2": [demo_id]}}
        voice_agi.policy = lambda: fake
        try:
            # 拨号授权：机主和共享账号都能拨，别人不行
            for endpoint, ok in (("20001", "1"), ("30001", "1"), ("40001", "0")):
                seen.clear()
                voice_agi.authorize({"agi_channel": "PJSIP/%s-0001" % endpoint}, 2)
                self.assertIn('SET VARIABLE XD_APPROVED "%s"' % ok, seen)
            # 来电：机主和共享账号的网页端点一起振铃
            seen.clear()
            voice_agi.app_endpoint({"agi_channel": "PJSIP/1101-0001"})
            self.assertIn('SET VARIABLE XD_WEB_ENDPOINTS "20001-30001"', seen)
            self.assertIn('SET VARIABLE XD_WEB_ENDPOINT "20001"', seen)
        finally:
            voice_agi.command, voice_agi.policy = original_command, original_policy


if __name__ == "__main__":
    unittest.main()
