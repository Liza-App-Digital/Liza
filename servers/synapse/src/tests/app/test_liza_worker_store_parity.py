"""Страж LABA-3238: фоновые обработчики форка видят свои методы хранилища на воркере.

На проде фоновые задачи (`run_background_tasks_on`) крутит отдельный процесс
`background_worker` со стором `GenericWorkerStore`, а не `DataStore` основного
процесса. 15.12 очередь отложенных падала там раз в секунду на
`'GenericWorkerStore' object has no attribute 'due_scheduled_messages'` — ни
одно сообщение не ушло, а однопроцессный смоук был зелёным.
"""

import ast
import importlib
import inspect

from synapse.app.generic_worker import GenericWorkerStore
from synapse.server import HomeServer
from synapse.storage.databases.main import DataStore

from tests import unittest

STORE_ATTRS = {"store", "_store", "main_store", "_main_store"}
# Атрибуты экземпляра SQLBaseStore — их нет в vars() классов.
INSTANCE_ATTRS = {"db_pool", "database_engine", "hs"}


def _fork_stores() -> list[type]:
    return [c for c in DataStore.__mro__ if c.__name__.startswith("Liza")]


def _defined_on(cls: type, name: str) -> bool:
    return any(name in vars(base) for base in cls.__mro__)


def _store_methods_used(module: object) -> set[str]:
    tree = ast.parse(inspect.getsource(module))
    used = set()
    for node in ast.walk(tree):
        if (
            isinstance(node, ast.Attribute)
            and isinstance(node.value, ast.Attribute)
            and node.value.attr in STORE_ATTRS
            and isinstance(node.value.value, ast.Name)
            and node.value.value.id == "self"
        ):
            used.add(node.attr)
    return used


class LizaWorkerStoreParityTestCase(unittest.TestCase):
    def test_fork_stores_are_present_on_workers(self) -> None:
        missing = [
            c.__name__ for c in _fork_stores() if c not in GenericWorkerStore.__mro__
        ]
        self.assertEqual(missing, [], "добавь стор в GenericWorkerStore")

    def test_background_handlers_use_only_worker_store_methods(self) -> None:
        handlers = [
            n
            for n in HomeServer.REQUIRED_ON_BACKGROUND_TASK_STARTUP
            if n.startswith("liza")
        ]
        self.assertTrue(
            handlers, "в REQUIRED_ON_BACKGROUND_TASK_STARTUP нет liza-обработчиков"
        )
        for name in handlers:
            module = importlib.import_module(f"synapse.handlers.{name}")
            missing = sorted(
                m
                for m in _store_methods_used(module)
                if m not in INSTANCE_ATTRS and not _defined_on(GenericWorkerStore, m)
            )
            self.assertEqual(missing, [], f"{name}: методов нет у GenericWorkerStore")
