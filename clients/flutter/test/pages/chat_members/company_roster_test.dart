import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart' show Membership;

import 'package:liza/pages/chat_members/company_member_entry.dart';

void main() {
  test('Состав компании исключает гостей групп, агентов и ожидающих входа', () {
    const directory = {'@member:local', '@member:remote'};
    for (final id in directory) {
      expect(isCompanyRosterMember(id, Membership.join, directory), isTrue);
      for (final state in Membership.values.where(
        (m) => m != Membership.join,
      )) {
        expect(isCompanyRosterMember(id, state, directory), isFalse);
      }
    }
    for (final id in ['@guest:local', '@agent:local', '@guest:remote']) {
      expect(isCompanyRosterMember(id, Membership.join, directory), isFalse);
    }
  });
}
