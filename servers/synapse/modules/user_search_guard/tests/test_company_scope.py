"""Тесты изоляции поиска по root-space компании (user_search_guard, №19–21)."""

import importlib.util
import pathlib
import unittest

_MOD_PATH = pathlib.Path(__file__).resolve().parents[1] / "_company.py"
_SPEC = importlib.util.spec_from_file_location("_user_search_company", _MOD_PATH)
_COMPANY = importlib.util.module_from_spec(_SPEC)
assert _SPEC and _SPEC.loader
_SPEC.loader.exec_module(_COMPANY)

can_access_space_directory = _COMPANY.can_access_space_directory
filter_users_by_space = _COMPANY.filter_users_by_space


class TestCompanySpaceFiltering(unittest.TestCase):
    def setUp(self):
        self.laba_root = {"@anna:laba.local", "@petr:laba.local", "@ilya:laba.local"}
        self.mayak_root = {"@anna:laba.local", "@olga:mayak.local", "@maria:mayak.local"}
        self.all_users = [
            {"user_id": "@anna:laba.local", "display_name": "Анна Орлова"},
            {"user_id": "@petr:laba.local", "display_name": "Пётр Сидоров"},
            {"user_id": "@ilya:laba.local", "display_name": "Илья Мамуткин"},
            {"user_id": "@olga:mayak.local", "display_name": "Ольга Орлова"},
            {"user_id": "@maria:mayak.local", "display_name": "Мария Бойкова"},
            {"user_id": "@guest:user.liza.ru", "display_name": "Внешний Гость"},
            {"user_id": "@denis:hidden.local", "display_name": "Денис Скрытый"},
        ]

    def test_member_access_checked_strictly_by_root_space(self):
        self.assertTrue(can_access_space_directory("@anna:laba.local", self.laba_root))
        self.assertFalse(can_access_space_directory("@olga:mayak.local", self.laba_root))
        # Гость отдельного чата не состоит в root-space → доступ запрещён
        self.assertFalse(can_access_space_directory("@guest:user.liza.ru", self.laba_root))
        self.assertFalse(can_access_space_directory(None, self.laba_root))

    def test_filter_inside_company_excludes_other_companies_and_chat_guests(self):
        # Анна состоит и в Laba, и в Маяке — в Laba Ольга, Мария, Гость и Денис скрыты.
        in_laba = [u["user_id"] for u in filter_users_by_space(self.all_users, self.laba_root)]
        self.assertEqual(in_laba, ["@anna:laba.local", "@petr:laba.local", "@ilya:laba.local"])

        in_mayak = [u["user_id"] for u in filter_users_by_space(self.all_users, self.mayak_root)]
        self.assertEqual(in_mayak, ["@anna:laba.local", "@olga:mayak.local", "@maria:mayak.local"])

    def test_invite_to_company_excludes_existing_members(self):
        # Сценарий С1: приглашение в Laba — убираем уже состоящих в root-space Laba.
        external = [
            u["user_id"]
            for u in filter_users_by_space(self.all_users, self.laba_root, exclude_members=True)
        ]
        self.assertNotIn("@anna:laba.local", external)
        self.assertNotIn("@petr:laba.local", external)
        self.assertIn("@olga:mayak.local", external)
        self.assertIn("@guest:user.liza.ru", external)


if __name__ == "__main__":
    unittest.main()
