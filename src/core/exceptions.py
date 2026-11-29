# -*- coding: utf-8 -*-
"""
Kalm 核心异常定义
================
用于执行器/提供商向调度器传递可自恢复的瞬态错误信号。
"""

from typing import Any, Dict, Optional


class TransientExecutionError(RuntimeError):
    """可自恢复的瞬态执行异常（如 CUDA Error 600 / aimdo vbar_fault / 后端进程意外退出）。"""

    def __init__(self, message: str, error_data: Optional[Dict[str, Any]] = None):
        super().__init__(message)
        self.error_data: Dict[str, Any] = error_data or {}
