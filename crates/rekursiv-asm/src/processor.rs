//! Project microinstructions. Numeric values are independent of the historical control word.
use crate::{Command, Status, Word};

macro_rules! field {
    ($name:ident { $($v:ident = $n:literal),+ $(,)? }) => {
        #[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
        #[repr(u8)]
        pub enum $name { #[default] $($v = $n),+ }
        impl std::str::FromStr for $name {
            type Err = ();
            fn from_str(s: &str) -> Result<Self, Self::Err> {
                $(if s.eq_ignore_ascii_case(stringify!($v)) {return Ok(Self::$v);})+
                Err(())
            }
        }
    };
}
field!(Bus { Immediate=0, Estk=1, Cstk=2, Object=3, Register=4, Apc=5, Ap=6, Sp=7, Namarg=8, Upcor=9, Q=10, Symbol=11, SymbolHigh=12, Device=13, Root=14 });
field!(Seq { Continue=0, Hold=1, Jump=2, ConditionalJump=3, Relative=4, ConditionalRelative=5, Bus=6, ConditionalBus=7, Return=8, ConditionalReturn=9, Dispatch=10, ConditionalDispatch=11, ConditionalMark=12, TwoWay=13, SavedReturn=14, Service=15 });
// LowSpace is OBJEKT's low-space line: free words or free identities are
// below a threshold that microcode loaded. Pending is the processor's
// pending flag, which microcode sets and clears.
field!(Condition { Always=0, Zero=1, Sign=2, Carry=3, Overflow=4, CorrectedSign=5, Symbol=6, Last=7, ControlZero=8, ObjectOk=9, Interrupt=10, LowSpace=11, Pending=12, Attention=13 });
// Attention is true when any of Interrupt, LowSpace or Pending is: one test
// for an instruction boundary with nothing deferred.
// The pending flag marks work that microcode has deferred to an instruction
// boundary, so the boundary can test for it without reading memory.
field!(Pending { None=0, Set=1, Clear=2 });
field!(Alu { Pass=0, Add=1, Sub=2, SubReverse=3, And=4, Or=5, Xor=6, Not=7, Rotate=8, MultiplySigned=9, MultiplyUnsigned=10, ProductHigh=11, ProductLow=12, Float=13, FloatStatus=14 });
// Numeric operations are independent of language primitive numbers.
field!(FloatOp { Add=0, Subtract=1, Multiply=2, Divide=3, Sqrt=4, Compare=5, FromSigned=6, ToSigned=7, FromUnsigned=8, ToUnsigned=9 });
field!(Precision { Binary32=0, Binary64=1 });
field!(Rounding { NearestEven=0, TowardZero=1, Down=2, Up=3, NearestAway=4 });
field!(Device { None=0, Read=1, Write=2 });
field!(Source { Register=0, Bus=1, Estk=2, Q=3, Branch=4 });
field!(Carry { Zero=0, One=1, ZeroFlag=2 });
field!(Shift { None=0, Left=1, Right=2, ArithmeticRight=3 });
field!(Address { Hold=0, Bus=1, Sp=2, Argument=3 });
field!(Pointer { Hold=0, Bus=1, Increment=2, Decrement=3 });
field!(Estk { Hold=0, Read=1, Bus=2, Alu=3, Compact=4, Wide=5 });
field!(Cstk { Hold=0, Read=1, Bus=2, Upcor=3, Apc=4, Ap=5, Sp=6, Increment=7, Decrement=8 });
field!(Apc { Hold=0, Bus=1, Increment=2, Step=3 });
field!(Fetch { Hold=0, Nam=1, Map=2, Both=3 });

// Collect requests collection from the mutator. Other nonzero controls are
// privileged operations inside the shared collection/recovery handler.
field!(Recovery { None=0, Begin=1, Root=2, Slot=3, Info=4, Mark=5, ReadBody=6, Stage=7, WriteBody=8, Commit=9, Return=10, Collect=11, Next=12, NextMarked=13, BeginMinor=14 });

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Instruction {
    pub data: Word,
    pub bus: Bus,
    pub seq: Seq,
    pub condition: Condition,
    pub invert: bool,
    pub halt: bool,
    pub mark: bool,
    pub symbol: bool,
    pub branch: u16,
    pub ra: u8,
    pub rb: u8,
    pub alu: Alu,
    pub float: FloatOp,
    pub rounding: Rounding,
    /// Binary64 reads even/odd register pairs; the complete result replaces product.
    pub precision: Precision,
    pub device: Device,
    pub write_root: bool,
    pub r: Source,
    pub s: Source,
    pub carry: Carry,
    pub shift: Shift,
    pub write_register: bool,
    pub load_q: bool,
    pub flags: bool,
    pub esp: Address,
    pub sp: Pointer,
    pub estk: Estk,
    pub csp: Pointer,
    pub cstk: Cstk,
    pub load_ap: bool,
    pub apc: Apc,
    pub fetch: Fetch,
    pub wrnam: bool,
    pub ahead: bool,
    pub reverse_selector: bool,
    pub subra: bool,
    pub subrb: bool,
    pub subbrch: bool,
    /// Uses the processor D bus in place of Command::data.
    pub object: Option<Command>,
    /// Retire a prepared memory command at acceptance. Independent local words
    /// may run until the next object/result/device/recovery/stop barrier. That
    /// barrier publishes the reply or reports the deferred fault before its own
    /// effects. At most one command may be outstanding.
    pub object_async: bool,
    pub compact_code: u8,
    pub recovery: Recovery,
    /// Allocation size comes from register A; the D bus still supplies the class.
    pub allocation_dynamic: bool,
    /// Set or clear the pending flag at retirement.
    pub pending: Pending,
}
impl Instruction {
    /// A blocking component access can explicitly ask to handle a bounds failure.
    pub fn checks_bounds(self) -> bool {
        self.condition == Condition::ObjectOk
            && self.invert
            && self.seq == Seq::ConditionalJump
            && !self.halt
            && !self.object_async
            && self
                .object
                .is_some_and(|c| c.pager == crate::Pager::None && c.memory != crate::Memory::None)
    }

    /// Instructions that must observe a completed asynchronous OBJEKT command.
    /// Dynamic local validation faults also drain before being reported.
    pub fn object_barrier(self) -> bool {
        self.object.is_some()
            || self.bus == Bus::Object
            || self.condition == Condition::ObjectOk
            || self.device != Device::None
            || self.recovery != Recovery::None
            || self.halt
            || self.seq == Seq::Service
    }
    /// Whether this instruction's OBJEKT command is launched: it retires on
    /// acceptance and its reply is joined by the next barrier. Explicitly
    /// launched prepared accesses, and every command that pages nothing or
    /// fetches (a launched Fetch is speculative and replayed on a miss),
    /// changes no low-space threshold, and is not itself a barrier for
    /// other reasons. A launched command that fails faults at its join.
    pub fn launches(self) -> bool {
        self.object_async
            || (self.object.is_some_and(|c| {
                matches!(c.pager, crate::Pager::None | crate::Pager::Fetch)
                    && !matches!(
                        c.register,
                        crate::Register::WordThreshold | crate::Register::IdentityThreshold
                    )
            }) && self.condition != Condition::ObjectOk
                && self.device == Device::None
                && self.recovery == Recovery::None
                && self.alu != Alu::Float
                && self.seq != Seq::Service
                && self.seq != Seq::Hold
                && !self.halt
                && !self.write_root)
    }
    pub fn literal(data: Word) -> Self {
        Self {
            data,
            ..Self::default()
        }
    }
    pub fn halt() -> Self {
        Self {
            halt: true,
            ..Self::default()
        }
    }
    /// Check static control-word constraints without packing the wire format.
    /// Executors also use this on fetched instructions, including modified code.
    pub fn validate(self) -> Result<(), Status> {
        // Harland pp. 87–88. B may pair with A only as A=SRC, B=DST.
        if (self.subrb && self.subbrch) || (self.reverse_selector && self.subra == self.subrb) {
            return Err(Status::BadCommand);
        }
        if self.wrnam && (self.apc != Apc::Increment || self.fetch != Fetch::Hold) {
            return Err(Status::BadCommand);
        }
        if self.ahead && !matches!(self.fetch, Fetch::Nam | Fetch::Both) {
            return Err(Status::BadCommand);
        }
        if self.object_async
            && (self.halt
                || self.seq == Seq::Service
                || self.recovery != Recovery::None
                || !self
                    .object
                    .is_some_and(|c| c.prepared && c.memory != crate::Memory::None))
        {
            return Err(Status::BadCommand);
        }
        // A collection request is a standalone instruction. It resumes at the
        // successor only after successful collection, without other effects.
        if self.recovery == Recovery::Collect
            && self
                != (Self {
                    recovery: Recovery::Collect,
                    ..Self::default()
                })
        {
            return Err(Status::BadCommand);
        }
        if self.ra >= 16 || self.rb >= 16 || self.compact_code > 3 {
            return Err(Status::BadCommand);
        }
        if (self.alu != Alu::Float
            && (self.float != FloatOp::Add
                || self.rounding != Rounding::NearestEven
                || self.precision != Precision::Binary32))
            || (self.alu == Alu::Float
                && (self.object.is_some()
                    || self.recovery != Recovery::None
                    || self.shift != Shift::None
                    || self.carry != Carry::Zero
                    || self.estk == Estk::Compact))
        {
            return Err(Status::BadCommand);
        }
        if self.precision == Precision::Binary64
            && (self.r != Source::Register
                || self.s != Source::Register
                || self.subra
                || self.subrb
                || !self.ra.is_multiple_of(2)
                || !self.rb.is_multiple_of(2))
        {
            return Err(Status::BadCommand);
        }
        if self.device != Device::None
            && (self.object.is_some() || self.alu == Alu::Float || self.recovery != Recovery::None)
        {
            return Err(Status::BadCommand);
        }
        if (self.write_root || self.bus == Bus::Root) && self.recovery != Recovery::None {
            return Err(Status::BadCommand);
        }
        if let Some(command) = self.object {
            command.validate()?;
        }
        Ok(())
    }
    /// Eight little-endian 32-bit lanes, loaded through the halted programming port.
    pub fn encode(self) -> Result<[u32; 8], Status> {
        self.validate()?;
        let mut words = [0u32; 8];
        let mut put = |offset: usize, width: usize, value: u64| {
            for bit in 0..width {
                if value >> bit & 1 != 0 {
                    words[(offset + bit) / 32] |= 1 << ((offset + bit) % 32);
                }
            }
        };
        put(0, 40, self.data.bits());
        put(40, 4, self.bus as u64);
        put(44, 4, self.seq as u64);
        put(48, 4, self.condition as u64);
        put(52, 1, self.invert as u64);
        put(53, 1, self.halt as u64);
        put(54, 1, self.mark as u64);
        put(55, 1, self.symbol as u64);
        put(56, 16, self.branch as u64);
        put(72, 4, self.ra as u64);
        put(76, 4, self.rb as u64);
        put(80, 4, self.alu as u64);
        put(84, 3, self.r as u64);
        put(87, 3, self.s as u64);
        put(90, 2, self.carry as u64);
        put(92, 2, self.shift as u64);
        put(95, 1, self.write_register as u64);
        put(96, 1, self.load_q as u64);
        put(97, 1, self.flags as u64);
        put(99, 2, self.esp as u64);
        put(101, 2, self.sp as u64);
        put(103, 3, self.estk as u64);
        put(106, 2, self.csp as u64);
        put(108, 4, self.cstk as u64);
        put(112, 1, self.load_ap as u64);
        put(114, 2, self.apc as u64);
        put(240, 1, self.reverse_selector as u64);
        put(239, 1, self.wrnam as u64);
        put(238, 1, self.ahead as u64);
        put(235, 1, self.subra as u64);
        put(236, 1, self.subrb as u64);
        put(237, 1, self.subbrch as u64);
        put(116, 2, self.fetch as u64);
        if let Some(command) = self.object {
            let p = command.encode()?;
            put(118, 1, 1);
            put(119, 4, p.pager as u64);
            put(123, 4, p.index as u64);
            put(127, 3, p.register as u64);
            put(130, 2, p.memory as u64);
            put(132, 4, p.read as u64);
            put(136, 1, p.load_vr as u64);
            put(137, 3, p.vr as u64);
            put(140, 1, p.check_type as u64);
            put(141, 40, p.expected_type);
            put(181, 24, p.alloc_size as u64);
            put(205, 1, p.alloc_scan as u64);
            put(227, 1, p.prepare as u64);
            put(228, 1, p.prepared as u64);
            put(233, 1, p.stream as u64);
            put(234, 1, p.advance as u64);
        }
        put(206, 6, self.compact_code as u64);
        put(212, 4, self.recovery as u64);
        put(216, 1, self.allocation_dynamic as u64);
        put(217, 4, self.float as u64);
        put(221, 3, self.rounding as u64);
        put(224, 2, self.device as u64);
        put(226, 1, self.write_root as u64);
        put(229, 1, self.object_async as u64);
        put(230, 1, self.precision as u64);
        put(231, 2, self.pending as u64);
        Ok(words)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn packing_has_explicit_positions() {
        let i = Instruction {
            data: Word::from_bits(0x123456789a).unwrap(),
            seq: Seq::Jump,
            branch: 0xbeef,
            ra: 3,
            rb: 9,
            ..Instruction::default()
        };
        assert_eq!(
            &i.encode().unwrap()[..3],
            &[0x3456789a, 0xef002012, 0x000093be]
        );
        assert!(Instruction { ra: 16, ..i }.encode().is_err());
    }
}
