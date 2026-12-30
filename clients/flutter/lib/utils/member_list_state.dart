import 'package:matrix/matrix.dart';

/// When the last member on a secondary tab leaves that state, the tab itself
/// disappears. Keep the selection in sync with the unfiltered roster.
Membership activeMembershipFilter(
  Membership selected,
  Iterable<Membership> roster,
) => selected == Membership.join || roster.contains(selected)
    ? selected
    : Membership.join;

/// Invited and knocking users have their own tabs and have not joined yet.
/// A partial local roster may be smaller than the server's joined count.
int visibleJoinedCount({
  required int? joinedCount,
  required Set<String> joinedIds,
  required Iterable<String> hiddenIds,
  required String? viewer,
}) {
  final total = joinedCount ?? joinedIds.length;
  final hidden = hiddenIds
      .where((id) => id != viewer && joinedIds.contains(id))
      .length;
  return (total - hidden).clamp(0, total);
}
