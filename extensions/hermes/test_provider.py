"""Run with a Hermes checkout on PYTHONPATH and a packaged qm on PATH."""
from hermes_constants import set_hermes_home_override, reset_hermes_home_override
import tempfile
import unittest
from pathlib import Path
from agent.memory_manager import MemoryManager
from quiximind_hermes import QuixiMind, register


class TestProvider(unittest.TestCase):
    def test_isolation(self):
        class Registry:
            def register_memory_provider(self, p):
                self.provider = p
        reg = Registry()
        register(reg)
        first = reg.provider
        register(reg)
        self.assertIsNot(first, reg.provider)
        with tempfile.TemporaryDirectory() as home:
            for extra in (dict(agent_context="cron"), dict(agent_context="subagent"), dict(incognito=True),
                          dict(gateway_session_key="tg:group:g", user_id="person")):
                p = QuixiMind()
                p.initialize("s", hermes_home=home, platform="cli", **extra)
                self.assertIsNone(p.bridge)
                self.assertEqual(p.prefetch("hello there"), "")
                p.shutdown()

    def test_manager_and_child(self):
        with tempfile.TemporaryDirectory() as home:
            p = QuixiMind()
            p.save_config({"token":"never_write", "capture":True},home)
            self.assertNotIn("never_write", (Path(home)/"quiximind/provider.json").read_text())
            self.addCleanup(reset_hermes_home_override, set_hermes_home_override(home))
            m = MemoryManager()
            m.add_provider(p)
            m.initialize_all("one", hermes_home=home, platform="cli")
            try:
                self.assertTrue(p.enabled)
                m.on_turn_start(1, "I prefer tea")
                m.sync_all("I prefer tea","Noted",session_id="one")
                self.assertTrue(m.flush_pending(timeout=3))
                m.on_memory_write("add","user","I prefer tea",{"session_id":"one"})
                m.on_memory_write("replace","user","I prefer coffee",{"session_id":"one","previous_content":"I prefer tea"})
                m.on_memory_write("remove","user","",{"session_id":"one","previous_content":"I prefer coffee"})
                m.on_session_switch("two",parent_session_id="one",reason="compression")
                p.sync_turn("green tea","fine",session_id="two")
                p.jobs.join()
                self.assertEqual(p.failed,0)
                rows=p.bridge.call("sessions",action="discover",query="tea",root_session_id="one")
                self.assertEqual({r["session_id"] for r in rows["items"]},{"one","two"})
                p.bridge.call("flush",session_id="two",flush_id="f",verified_quotes=["mossy canyon"],
                    facts=[{"kind":"fact","content":"mossy canyon","evidence":[{"owner_quote":"mossy canyon"}]}])
                self.assertIn("mossy canyon",p.prefetch("mossy canyon"))
                self.assertEqual(p.recall_status().count,1)
                p.on_turn_start(2,"bot",author_is_bot=True)
                self.assertEqual(p.prefetch("mossy canyon"),"")
                self.assertIsNone(p.recall_status())
            finally:
                m.shutdown_all()
                self.assertFalse(p.worker.is_alive())

if __name__=="__main__":
    unittest.main()
