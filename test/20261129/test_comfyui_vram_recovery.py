# -*- coding: utf-8 -*-
"""
ComfyUI 队列资源策略兼容与 CUDA/VBAR 瞬态错误自恢复测试
==============================================================
验证：
1. scheduler._maybe_free_resources 保留同服务连续成功任务 skipping free（避免模型反复加载），
   仅在任务失败、下一任务不同类型或队列为空时执行释放
2. ComfyUIProvider / _ComfyUIClient 准确识别 Fault failed: 2 / CUDA API FAILED (600) 等瞬态错误
   （含 recent_logs 联合判定），普通错误不误判
3. scheduler._execute_task_logic 针对瞬态错误默认启用通用自恢复：首次触发 /free + 退避重试，
   连续失败或进程离线时触发 service_controller.restart
4. 重试耗尽与用户手动取消边界行为正确
5. service_controller.stop(force=True) 与 restart() 支持 auto_start=True 的托管服务
"""

import json
import os
import sys
import unittest
from unittest.mock import MagicMock, patch

sys.path.insert(0, os.path.abspath("."))

from src.core.exceptions import TransientExecutionError
from src.core.executors import comfyui as comfyui_executor
from src.core.providers.image.comfyui import (
    _ComfyUIClient,
    is_transient_comfyui_error,
)
from src.core.scheduler import scheduler
from src.core.service_controller import service_controller
from src.core.task_manager import TaskManager
from src.core.ws_manager import ws_manager


def _clear_scheduler_queue():
    with scheduler.task_queue.mutex:
        scheduler.task_queue.queue.clear()
        scheduler.task_queue.unfinished_tasks = 0


class TestComfyUIVramRecovery(unittest.TestCase):
    def setUp(self):
        _clear_scheduler_queue()
        scheduler._consecutive_transient_failures.clear()

    def tearDown(self):
        _clear_scheduler_queue()
        scheduler._consecutive_transient_failures.clear()

    def test_01_maybe_free_resources_preserves_skip_on_same_type_success(self):
        """同服务连续任务成功时保持 skipping free，不反复卸载模型"""
        scheduler.task_queue.put({"type": "comfyui", "id": "next-1", "client_id": "c1", "payload": {}})

        with patch.object(scheduler, "_free_service_resources") as mock_free:
            scheduler._maybe_free_resources("ComfyUI", "comfyui", task_failed=False)

        mock_free.assert_not_called()

    def test_02_maybe_free_resources_frees_on_task_failure_or_empty_queue(self):
        """当前任务失败时即便下一任务同类型也强制释放；队列为空时正常释放"""
        scheduler.task_queue.put({"type": "comfyui", "id": "next-1", "client_id": "c1", "payload": {}})
        with patch.object(scheduler, "_free_service_resources") as mock_free:
            scheduler._maybe_free_resources("ComfyUI", "comfyui", task_failed=True)
        mock_free.assert_called_once_with("ComfyUI")

        _clear_scheduler_queue()
        with patch.object(scheduler, "_free_service_resources") as mock_free_empty:
            scheduler._maybe_free_resources("ComfyUI", "comfyui", task_failed=False)
        mock_free_empty.assert_called_once_with("ComfyUI")

    def test_03_transient_error_detection_and_ws_handling(self):
        """准确识别 Fault failed: 2 与 aimdo CUDA Error 600，普通错误不误判为瞬态错误"""
        self.assertTrue(is_transient_comfyui_error('{"exception_message": "Fault failed: 2"}'))
        self.assertTrue(
            is_transient_comfyui_error(
                '{"exception_message": "Fault failed", "traceback": ["comfy_aimdo/model_vbar.py"]}',
                recent_logs=[
                    "aimdo: src/plat.h:177:ERROR:CUDA API FAILED (600): err = cuMemSetAccess: device not ready"
                ],
            )
        )
        self.assertFalse(is_transient_comfyui_error('{"exception_message": "Invalid input image shape"}'))

        client = _ComfyUIClient("127.0.0.1", 7011, service_name="ComfyUI")
        err_msg = json.dumps({
            "type": "execution_error",
            "data": {
                "node_id": "136",
                "node_type": "MiniMaxH3ReferenceToVideo",
                "exception_type": "RuntimeError",
                "exception_message": "Fault failed: 2",
            },
        })
        mock_ws = MagicMock()
        mock_ws.recv.side_effect = [err_msg]
        cb = MagicMock()
        with patch("src.core.providers.image.comfyui.websocket.create_connection", return_value=mock_ws), \
             patch.object(service_controller, "get_recent_logs", return_value=[]):
            with self.assertRaises(TransientExecutionError) as ctx:
                client._track_progress("t_err_1", "p1", "c1", cb)
        self.assertIn("Fault failed: 2", str(ctx.exception))
        cb.assert_not_called()

        normal_err_msg = json.dumps({
            "type": "execution_error",
            "data": {"node_id": "10", "exception_message": "Model file not found"},
        })
        mock_ws2 = MagicMock()
        mock_ws2.recv.side_effect = [normal_err_msg]
        cb2 = MagicMock()
        with patch("src.core.providers.image.comfyui.websocket.create_connection", return_value=mock_ws2), \
             patch.object(service_controller, "get_recent_logs", return_value=[]):
            with self.assertRaises(RuntimeError) as ctx2:
                client._track_progress("t_err_2", "p2", "c1", cb2)
        self.assertNotIsInstance(ctx2.exception, TransientExecutionError)
        cb2.assert_called_once()

    def test_04_scheduler_retries_transient_error_with_default_recovery(self):
        """无需 services.yaml 特例配置，瞬态异常默认触发 /free + 退避重试并成功"""
        tid = TaskManager.create_task("comfyui", client_id="c_retry")
        TaskManager.update_task(tid, TaskManager.STATUS_RUNNING)

        mock_provider = MagicMock()
        mock_provider.generate_image.side_effect = [
            TransientExecutionError("ComfyUI transient execution error: Fault failed: 2", error_data={"type": "execution_error"}),
            {"136": {"videos": [{"filename": "ok.mp4"}]}},
        ]

        with patch.dict(scheduler.task_executors, {"comfyui": comfyui_executor.execute}), \
             patch("src.core.executors.comfyui.image_provider_manager.get_provider", return_value=mock_provider), \
             patch.object(service_controller, "get_service_config", return_value={}), \
             patch.object(service_controller, "status", return_value={"running": True}), \
             patch.object(scheduler, "_free_service_resources") as mock_free, \
             patch.object(scheduler, "_sleep_interruptible", return_value=True) as mock_sleep, \
             patch.object(service_controller, "restart") as mock_restart, \
             patch.object(ws_manager, "send") as mock_ws_send:
            scheduler._execute_task_logic(
                "comfyui",
                tid,
                {"workflow": {"136": {}}, "final_output_node_id": "136", "client_id": "c_retry"},
                service_name="ComfyUI",
            )

        self.assertEqual(mock_provider.generate_image.call_count, 2)
        mock_free.assert_called_once_with("ComfyUI")
        mock_sleep.assert_called_once_with(3.0, task_id=tid)
        mock_restart.assert_not_called()
        self.assertEqual(TaskManager.get_task(tid)["status"], TaskManager.STATUS_SUCCESS)
        sent_types = [call.args[1].get("type") for call in mock_ws_send.call_args_list]
        self.assertNotIn("task_failed", sent_types)
        self.assertIn("task_complete", sent_types)

    def test_05_scheduler_restarts_service_on_consecutive_transient_failures(self):
        """连续两次瞬态异常触发 service_controller.restart 重置 CUDA 上下文，第三次重试成功"""
        tid = TaskManager.create_task("comfyui", client_id="c_restart")
        TaskManager.update_task(tid, TaskManager.STATUS_RUNNING)

        mock_provider = MagicMock()
        mock_provider.generate_image.side_effect = [
            TransientExecutionError("Fault failed: 2"),
            TransientExecutionError("CUDA API FAILED (600)"),
            {"136": {"videos": [{"filename": "recovered.mp4"}]}},
        ]

        with patch.dict(scheduler.task_executors, {"comfyui": comfyui_executor.execute}), \
             patch("src.core.executors.comfyui.image_provider_manager.get_provider", return_value=mock_provider), \
             patch.object(service_controller, "get_service_config", return_value={}), \
             patch.object(service_controller, "status", return_value={"running": True}), \
             patch.object(scheduler, "_free_service_resources") as mock_free, \
             patch.object(scheduler, "_sleep_interruptible", return_value=True), \
             patch.object(service_controller, "restart", return_value=True) as mock_restart, \
             patch.object(ws_manager, "send"):
            scheduler._execute_task_logic(
                "comfyui",
                tid,
                {"workflow": {"136": {}}, "final_output_node_id": "136", "client_id": "c_restart"},
                service_name="ComfyUI",
            )

        self.assertEqual(mock_provider.generate_image.call_count, 3)
        mock_free.assert_called_once_with("ComfyUI")
        mock_restart.assert_called_once_with("ComfyUI", timeout=scheduler.startup_timeout)
        self.assertEqual(scheduler._consecutive_transient_failures.get("ComfyUI"), 0)
        self.assertEqual(TaskManager.get_task(tid)["status"], TaskManager.STATUS_SUCCESS)

    def test_06_retry_exhaustion_marks_failed_and_cancelled_aborts_retry(self):
        """重试耗尽时正确置为 FAILED 并下发错误；用户取消时立即停止重试"""
        tid1 = TaskManager.create_task("comfyui", client_id="c_exhaust")
        TaskManager.update_task(tid1, TaskManager.STATUS_RUNNING)
        err_data = {"type": "execution_error", "data": {"exception_message": "Fault failed: 2"}}

        mock_provider = MagicMock()
        mock_provider.generate_image.side_effect = [
            TransientExecutionError("Fault failed: 2", error_data=err_data),
            TransientExecutionError("Fault failed: 2", error_data=err_data),
            TransientExecutionError("Fault failed: 2", error_data=err_data),
        ]
        with patch.dict(scheduler.task_executors, {"comfyui": comfyui_executor.execute}), \
             patch("src.core.executors.comfyui.image_provider_manager.get_provider", return_value=mock_provider), \
             patch.object(service_controller, "get_service_config", return_value={}), \
             patch.object(service_controller, "status", return_value={"running": True}), \
             patch.object(scheduler, "_free_service_resources"), \
             patch.object(scheduler, "_sleep_interruptible", return_value=True), \
             patch.object(service_controller, "restart", return_value=True), \
             patch.object(ws_manager, "send") as mock_ws_send:
            scheduler._execute_task_logic(
                "comfyui",
                tid1,
                {"workflow": {"1": {}}, "final_output_node_id": "1", "client_id": "c_exhaust"},
                service_name="ComfyUI",
            )

        self.assertEqual(mock_provider.generate_image.call_count, 3)
        self.assertEqual(TaskManager.get_task(tid1)["status"], TaskManager.STATUS_FAILED)
        sent_types = [call.args[1].get("type") for call in mock_ws_send.call_args_list]
        self.assertIn("execution_error", sent_types)
        self.assertIn("task_failed", sent_types)

        tid2 = TaskManager.create_task("comfyui", client_id="c_cancel")
        TaskManager.update_task(tid2, TaskManager.STATUS_RUNNING)
        evt = TaskManager.register_abort_event(tid2)

        def _fail_and_cancel(*args, **kwargs):
            evt.set()
            raise TransientExecutionError("Fault failed: 2")

        mock_provider2 = MagicMock()
        mock_provider2.generate_image.side_effect = _fail_and_cancel
        try:
            with patch.dict(scheduler.task_executors, {"comfyui": comfyui_executor.execute}), \
                 patch("src.core.executors.comfyui.image_provider_manager.get_provider", return_value=mock_provider2), \
                 patch.object(service_controller, "get_service_config", return_value={}), \
                 patch.object(scheduler, "_free_service_resources") as mock_free2, \
                 patch.object(ws_manager, "send"):
                scheduler._execute_task_logic(
                    "comfyui",
                    tid2,
                    {"workflow": {"1": {}}, "final_output_node_id": "1", "client_id": "c_cancel"},
                    service_name="ComfyUI",
                )
        finally:
            TaskManager.unregister_abort_event(tid2)

        self.assertEqual(mock_provider2.generate_image.call_count, 1)
        mock_free2.assert_not_called()
        self.assertEqual(TaskManager.get_task(tid2)["status"], TaskManager.STATUS_FAILED)

    def test_07_service_controller_restart_and_recent_logs(self):
        """验证 auto_start=True 服务支持 restart(stop(force=True)+safe_start) 及日志缓冲"""
        service_controller._append_recent_log("ComfyUI", "aimdo: CUDA API FAILED (600)")
        logs = service_controller.get_recent_logs("ComfyUI", limit=10)
        self.assertIn("aimdo: CUDA API FAILED (600)", logs)

        with patch.object(service_controller, "stop") as mock_stop, \
             patch.object(service_controller, "safe_start") as mock_start, \
             patch("src.core.service_controller.time.sleep"):
            ok = service_controller.restart("ComfyUI", timeout=120, settle_seconds=0.1)

        self.assertTrue(ok)
        mock_stop.assert_called_once_with("ComfyUI", force=True)
        mock_start.assert_called_once()

    def test_08_inter_task_cooldown_only_when_next_task_exists(self):
        """默认 task_cooldown_seconds=2.0；有后续排队任务时冷却且不卸模型，队列空时不等待"""
        from src.logic.yaml_config_loader import yaml_config_loader

        self.assertEqual(float(yaml_config_loader.get("scheduler.task_cooldown_seconds")), 2.0)
        self.assertEqual(scheduler.task_cooldown_seconds, 2.0)
        self.assertEqual(yaml_config_loader.get("scheduler.asset_upload_timeout"), 30)
        self.assertEqual(scheduler.asset_upload_timeout, 30)

        # 队列为空：不等待
        with patch.object(scheduler, "_sleep_interruptible") as mock_sleep_empty:
            scheduler._wait_task_cooldown_if_needed()
        mock_sleep_empty.assert_not_called()

        # 队列有同类型后续任务：skipping free 且执行 2.0s 交接冷却
        scheduler.task_queue.put({"type": "comfyui", "id": "next-queued", "client_id": "c1", "payload": {}})
        with patch.object(scheduler, "_free_service_resources") as mock_free, \
             patch.object(scheduler, "_sleep_interruptible", return_value=True) as mock_sleep:
            scheduler._maybe_free_resources("ComfyUI", "comfyui", task_failed=False)
            scheduler._wait_task_cooldown_if_needed()

        mock_free.assert_not_called()
        mock_sleep.assert_called_once_with(2.0)


if __name__ == "__main__":
    unittest.main(verbosity=2)
