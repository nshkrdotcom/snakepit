import unittest
from dataclasses import replace
from lane_model import Job, State, explore, invariant, step


class LaneHistories(unittest.TestCase):
    def run_history(self, history, state=None):
        state = State() if state is None else state
        for event in history:
            state = step(state, event)
            invariant(state)
        return state

    def test_bounded_two_caller_two_member_schedules(self):
        states, edges, covered = explore(7)
        self.assertGreater(states, 1000)
        self.assertTrue({'reserve', 'claim', 'withdraw', 'death', 'deadline',
            'send_accepted', 'send_unsent', 'terminal_copy', 'terminal_handle',
            'publish', 'ack_fail', 'native_renew', 'guest_renew', 'retire_proof',
            'retire_unresolved', 'exclude'} <= covered)
        print(f"lane model depth=7 states={states} transitions={edges}")

    def test_completed_receipt_survives_ack_failure_and_late_messages(self):
        state = self.run_history([('reserve', 0, 0), ('claim', 0, 0),
            ('send_accepted', 0, 0), ('terminal_copy', 0, 0), ('ack_fail', 0, 0),
            ('deadline', 0, 0), ('retire_proof', 0, 0),
            ('terminal_copy', 0, 0), ('publish', 0, 0)])
        self.assertEqual(state.jobs[0].receipt, 'copy')
        self.assertEqual(state.jobs[0].replies, 1)
        self.assertEqual(state.members[0].cleanup, 'confirmed')
        self.assertFalse(state.debt)

    def test_parked_death_does_not_cancel_maintenance_or_dispatch_caller(self):
        state = self.run_history([('reserve', 0, 0), ('claim', 0, 0),
            ('native_renew', 0, 0), ('death', 0, 0)])
        self.assertTrue(state.members[0].renewal)
        state = self.run_history([('guest_renew', 0, 0), ('send_accepted', 0, 0)], state)
        self.assertFalse(state.dispatched)
        self.assertEqual(state.members[0].lane, 'idle')

    def test_owner_death_before_publication_never_exposes_a_handle(self):
        state = self.run_history([('reserve', 0, 0), ('claim', 0, 0),
            ('send_accepted', 0, 0), ('terminal_handle', 0, 0), ('death', 0, 0),
            ('publish', 0, 0), ('retire_unresolved', 0, 0)])
        self.assertFalse(state.jobs[0].published)
        self.assertEqual(state.jobs[0].receipt, 'handle')
        self.assertEqual(state.debt, frozenset({(0, 0)}))

    def test_fair_member_progress_after_finite_failure_and_scope_exclusion(self):
        initial = replace(State(), jobs=(Job(scope=0), Job()))
        state = self.run_history([('exclude', 0, 0), ('reserve', 1, 1),
            ('claim', 1, 1), ('send_accepted', 1, 1), ('terminal_copy', 1, 1),
            ('ack', 1, 1)], initial)
        self.assertEqual(state.jobs[0].state, 'rejected')
        self.assertEqual(state.jobs[0].replies, 1)
        self.assertEqual(state.jobs[1].state, 'completed')
        self.assertEqual(state.jobs[1].replies, 1)
        self.assertFalse(state.queue)

    def test_death_at_each_cut_never_replays(self):
        chain = [('reserve', 0, 0), ('claim', 0, 0), ('send_accepted', 0, 0),
                 ('terminal_handle', 0, 0), ('publish', 0, 0)]
        for cut in range(len(chain) + 1):
            with self.subTest(cut=cut):
                state = self.run_history(chain[:cut] + [('death', 0, 0)] + chain[cut:])
                self.assertLessEqual(len(state.dispatched), 1)
                self.assertFalse(state.jobs[0].published and not state.jobs[0].confirmed)


if __name__ == '__main__':
    unittest.main(verbosity=2)
