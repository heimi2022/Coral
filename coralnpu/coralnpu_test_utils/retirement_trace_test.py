"""Tests for the software-only CROB retirement observer."""

from types import SimpleNamespace
import unittest

from coralnpu_test_utils.core_mini_axi_interface import RetirementTrace


class RetirementTraceTest(unittest.TestCase):
  def setUp(self):
    self.dut = SimpleNamespace()
    self.drive("io_aresetn", 1)
    for lane in range(2):
      self.drive(f"io_debug_dispatch_{lane}_instFire", 0)
      self.drive(f"io_debug_rb_inst_{lane}_valid", 0)
    self.trace = RetirementTrace(self.dut)

  def drive(self, name, value):
    setattr(self.dut, name, SimpleNamespace(value=value))

  def dispatch(self, lane, index, position, pc, inst):
    prefix = f"io_debug_dispatch_{lane}"
    for field, value in dict(instFire=1, robAge_index=index,
                            robAge_position=position, instAddr=pc,
                            instInst=inst).items():
      self.drive(prefix + "_" + field, value)

  def retire(self, lane, index, position, compressed, pc=0, inst=0, trap=0):
    prefix = f"io_debug_rb_inst_{lane}"
    for field, value in dict(valid=1, bits_age_index=index,
                            bits_age_position=position,
                            bits_compressed=compressed, bits_pc=pc,
                            bits_inst=inst, bits_trap=trap).items():
      self.drive(prefix + "_" + field, value)

  def test_compressed_identity_and_age_wrap(self):
    self.dispatch(0, 7, 0, 0x100, 0x2b)
    self.dispatch(1, 7, 1, 0x200, 0x0b)
    self.assertEqual(self.trace.sample(), [])
    for lane in range(2):
      self.drive(f"io_debug_dispatch_{lane}_instFire", 0)
    self.retire(0, 7, 0, 1)
    self.retire(1, 7, 1, 1)
    records = [record for _, record in self.trace.sample()]
    self.assertEqual([(r.pc, r.inst) for r in records], [(0x100, 0x2b), (0x200, 0x0b)])
    self.assertTrue(all(r.compressed for r in records))
    self.assertEqual(self.trace.dispatched, {})

  def test_trap_uses_hardware_identity_and_clears_younger_records(self):
    self.dispatch(0, 9, 0, 0x400, 0x13)
    self.retire(0, 3, 0, 0, pc=0x100, inst=0x73, trap=1)
    records = self.trace.sample()
    self.assertEqual(records[0][1].pc, 0x100)
    self.assertTrue(records[0][1].trap)
    self.assertEqual(self.trace.dispatched, {})

  def test_reset_discards_dispatch_records(self):
    self.dispatch(0, 4, 0, 0x100, 0x13)
    self.trace.sample()
    self.drive("io_aresetn", 0)
    self.assertEqual(self.trace.sample(), [])
    self.assertEqual(self.trace.dispatched, {})

  def test_missing_compressed_dispatch_is_not_silently_accepted(self):
    self.retire(0, 4, 0, 1)
    with self.assertRaisesRegex(AssertionError, "No dispatch record"):
      self.trace.sample()


if __name__ == "__main__":
  unittest.main()
