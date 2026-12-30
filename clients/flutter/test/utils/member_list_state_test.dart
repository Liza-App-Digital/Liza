import 'package:flutter_test/flutter_test.dart';

import 'package:matrix/matrix.dart';

import 'package:liza/utils/member_list_state.dart';

void main() {
  for (final selected in [
    Membership.invite,
    Membership.knock,
    Membership.ban,
  ]) {
    test('returns to joined when the last $selected row disappears', () {
      expect(
        activeMembershipFilter(selected, [Membership.join, selected]),
        selected,
      );
      expect(
        activeMembershipFilter(selected, [Membership.join]),
        Membership.join,
      );
    });
  }

  test('approval moves a knock to invites without selecting a hidden tab', () {
    const roster = [Membership.join, Membership.invite];
    expect(activeMembershipFilter(Membership.knock, roster), Membership.join);
    expect(activeMembershipFilter(Membership.join, roster), Membership.join);
  });

  test('counts only joined users and excludes hidden current members once', () {
    int count(int? total, Set<String> joined, Iterable<String> hidden) =>
        visibleJoinedCount(
          joinedCount: total,
          joinedIds: joined,
          hiddenIds: hidden,
          viewer: 'owner',
        );
    expect(count(null, {'owner'}, ['owner', 'guest']), 1);
    expect(count(2, {'owner', 'guest'}, ['owner', 'guest', 'left']), 1);
    expect(count(2, {'owner', 'guest'}, []), 2);
    expect(count(8, {'owner', 'guest'}, ['guest']), 7);
  });
}
