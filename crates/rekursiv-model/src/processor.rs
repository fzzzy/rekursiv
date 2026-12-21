//! Instruction semantics shared by the RTL test oracle and native emulator.
//! This layer predicts local retirement only. Executors supply object/device
//! responses and recovery control. RTL alone defines cycle timing.
use rekursiv_asm::{processor::*, Command, Word};

// Matches the simulation wrapper. Individual RTL modules remain parameterized.
pub const CODE_WORDS: usize = 8192;
pub const STACK_WORDS: usize = 32;
pub const NAM_WORDS: usize = 256;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Processor {
    pub pc: u16,
    pub upcor: u16,
    pub mark: u16,
    pub ucar: u16,
    pub sp: u32,
    pub esp: u32,
    pub csp: u32,
    pub ap: u32,
    pub apc: u32,
    pub estkr: u64,
    pub cstkr: u32,
    pub symbol: u64,
    pub object: u64,
    pub device: u32,
    pub roots: Option<[Word; 32]>,
    pub q: u32,
    pub product: u64,
    pub flags: u8,
    pub fp_flags: u8,
    pub lastcc: bool,
    pub opcode: usize,
    pub namarg: u32,
    /// Runtime instructions are private to this processor, separate from the boot image.
    pub nam_writes: Option<Box<[Option<u64>; NAM_WORDS]>>,
    pub buffered_operand: Option<u32>,
    pub rf: [u32; 16],
    pub estk: [u64; STACK_WORDS],
    pub cstk: [u32; STACK_WORDS],
    pub halted: bool,
    pub service: bool,
    pub service_code: u8,
    /// The pending flag: microcode sets and clears it and tests it with the
    /// Pending condition.
    pub pending: bool,
    /// OBJEKT's low-space line as the LowSpace condition sees it. An executor
    /// copies it from the object model before each instruction; it is an
    /// input, not state that instructions write.
    pub low_space: bool,
}
impl Default for Processor {
    fn default() -> Self {
        Self {
            pc: 0,
            upcor: 0,
            mark: 0,
            ucar: 0,
            sp: 0,
            esp: 0,
            csp: 0,
            ap: 0,
            apc: 0,
            estkr: 0,
            cstkr: 0,
            symbol: 0,
            object: 0,
            device: 0,
            roots: None,
            q: 0,
            product: 0,
            flags: 0,
            fp_flags: 0,
            lastcc: false,
            opcode: 0,
            namarg: 0,
            nam_writes: None,
            buffered_operand: None,
            rf: [0; 16],
            estk: [0; STACK_WORDS],
            cstk: [0; STACK_WORDS],
            halted: false,
            service: false,
            service_code: 0,
            pending: false,
            low_space: false,
        }
    }
}
#[derive(Clone, Debug)]
pub struct Image {
    pub code: Vec<Option<Instruction>>,
    pub nam: Vec<Option<u64>>,
    pub map: Vec<Option<u16>>,
    pub collector_entry: Option<u16>,
    pub roots: [Word; 32],
}
impl Default for Image {
    fn default() -> Self {
        Self {
            code: vec![None; CODE_WORDS],
            nam: vec![None; NAM_WORDS],
            map: vec![None; 1024],
            collector_entry: None,
            roots: [Word::ZERO; 32],
        }
    }
}
impl Image {
    pub fn from_assembly(
        assembly: &rekursiv_asm::text::Assembly,
    ) -> Result<Self, rekursiv_asm::Status> {
        use rekursiv_asm::Status;
        let mut image = Self::default();
        for (&address, &i) in &assembly.code {
            *image
                .code
                .get_mut(address as usize)
                .ok_or(Status::BoundsError)? = Some(i);
        }
        for (&address, &word) in &assembly.nam {
            *image
                .nam
                .get_mut(address as usize)
                .ok_or(Status::BoundsError)? = Some(word);
        }
        for (&opcode, &target) in &assembly.map {
            if target as usize >= CODE_WORDS {
                return Err(Status::BoundsError);
            }
            image.map[opcode as usize] = Some(target);
        }
        for (&slot, &word) in &assembly.roots {
            image.roots[slot as usize] = word;
        }
        for entry in [assembly.entry, assembly.collector].into_iter().flatten() {
            if !image.code.get(entry as usize).is_some_and(Option::is_some) {
                return Err(Status::BadCommand);
            }
        }
        image.collector_entry = assembly.collector;
        Ok(image)
    }

    /// Install the machine collector in free control-store space. Its ordinary
    /// microinstructions use the same encoder and processor as application code.
    pub fn with_ram_collector(mut self, entry: u16) -> Result<Self, rekursiv_asm::Status> {
        let code = rekursiv_asm::collector::program(entry, 20 + STACK_WORDS + 2 * CODE_WORDS + 32)?;
        let end = entry as usize + code.len();
        if end > self.code.len() || self.code[entry as usize..end].iter().any(Option::is_some) {
            return Err(rekursiv_asm::Status::BadCommand);
        }
        for (slot, instruction) in self.code[entry as usize..end].iter_mut().zip(code) {
            *slot = Some(instruction);
        }
        self.collector_entry = Some(entry);
        Ok(self)
    }
    pub fn program(instructions: &[Instruction]) -> Self {
        assert!(instructions.len() <= CODE_WORDS);
        let mut image = Self::default();
        for (slot, instruction) in image.code.iter_mut().zip(instructions) {
            *slot = Some(*instruction);
        }
        image
    }
}
/// A validated instruction's local writes, held until external operations
/// succeed. Arrays stay in Processor: a control word can write at most one
/// register, one cell in each stack, and one root. Dropping this value aborts
/// all local effects, including flags, sequencer state, and cached stack tops.
///
/// Scalar next-values are small and allow simultaneous destinations to use
/// the old operands. Object/device results are supplied by the executor before
/// commit. The image supplies initial roots only on the first successful commit.
#[derive(Debug)]
pub struct PendingWrites {
    pc: u16,
    upcor: u16,
    mark: u16,
    ucar: u16,
    sp: u32,
    esp: u32,
    csp: u32,
    ap: u32,
    apc: u32,
    estkr: u64,
    cstkr: u32,
    symbol: u64,
    pub object: u64,
    pub device: u32,
    q: u32,
    product: u64,
    flags: u8,
    fp_flags: u8,
    lastcc: bool,
    pending: bool,
    opcode: usize,
    namarg: u32,
    buffered_operand: Option<u32>,
    halted: bool,
    service: bool,
    service_code: u8,
    register: Option<(usize, u32)>,
    estk: Option<(usize, u64)>,
    cstk: Option<(usize, u32)>,
    nam_write: Option<(usize, u64)>,
    root: Option<(usize, Word)>,
    held: bool,
}
impl PendingWrites {
    fn unchanged(cpu: &Processor) -> Self {
        Self {
            pc: cpu.pc,
            upcor: cpu.upcor,
            mark: cpu.mark,
            ucar: cpu.ucar,
            sp: cpu.sp,
            esp: cpu.esp,
            csp: cpu.csp,
            ap: cpu.ap,
            apc: cpu.apc,
            estkr: cpu.estkr,
            cstkr: cpu.cstkr,
            symbol: cpu.symbol,
            object: cpu.object,
            device: cpu.device,
            q: cpu.q,
            product: cpu.product,
            flags: cpu.flags,
            fp_flags: cpu.fp_flags,
            lastcc: cpu.lastcc,
            pending: cpu.pending,
            opcode: cpu.opcode,
            namarg: cpu.namarg,
            buffered_operand: cpu.buffered_operand,
            halted: cpu.halted,
            service: cpu.service,
            service_code: cpu.service_code,
            register: None,
            estk: None,
            cstk: None,
            nam_write: None,
            root: None,
            held: false,
        }
    }
    /// Apply to the processor used during preparation, after its object/device
    /// operation succeeds. No fallible work or operand reads occur here.
    pub fn commit(self, cpu: &mut Processor, image: &Image) {
        if cpu.roots.is_none() {
            cpu.roots = Some(image.roots);
        }
        if self.held {
            return;
        }
        cpu.pc = self.pc;
        cpu.upcor = self.upcor;
        cpu.mark = self.mark;
        cpu.ucar = self.ucar;
        cpu.sp = self.sp;
        cpu.esp = self.esp;
        cpu.csp = self.csp;
        cpu.ap = self.ap;
        cpu.apc = self.apc;
        cpu.estkr = self.estkr;
        cpu.cstkr = self.cstkr;
        cpu.symbol = self.symbol;
        cpu.object = self.object;
        cpu.device = self.device;
        cpu.q = self.q;
        cpu.product = self.product;
        cpu.flags = self.flags;
        cpu.fp_flags = self.fp_flags;
        cpu.lastcc = self.lastcc;
        cpu.pending = self.pending;
        cpu.opcode = self.opcode;
        if let Some((address, word)) = self.nam_write {
            cpu.nam_writes
                .get_or_insert_with(|| Box::new([None; NAM_WORDS]))[address] = Some(word);
        }
        cpu.namarg = self.namarg;
        cpu.buffered_operand = self.buffered_operand;
        cpu.halted = self.halted;
        cpu.service = self.service;
        cpu.service_code = self.service_code;
        if let Some((index, value)) = self.register {
            cpu.rf[index] = value;
        }
        if let Some((index, value)) = self.estk {
            cpu.estk[index] = value;
        }
        if let Some((index, value)) = self.cstk {
            cpu.cstk[index] = value;
        }
        if let Some((index, value)) = self.root {
            cpu.roots.as_mut().unwrap()[index] = value;
        }
    }
}

impl Processor {
    /// On a handled range error only the sequencer advances.
    pub fn bounds_branch(&self, i: Instruction) -> PendingWrites {
        debug_assert!(i.checks_bounds());
        let mut next = PendingWrites::unchanged(self);
        next.lastcc = true;
        next.upcor = self.pc + 1;
        next.pc = i.branch;
        next
    }

    /// SUBX selects the ALU register ports from the current NAM operand.
    pub fn register_a(&self, i: Instruction) -> usize {
        if i.subra {
            let shift = if i.reverse_selector { 24 } else { 20 };
            ((self.namarg >> shift) & 15) as usize
        } else {
            i.ra as usize
        }
    }
    pub fn bus(&self, i: Instruction) -> u64 {
        match i.bus {
            Bus::Immediate => i.data.bits(),
            Bus::Estk => self.estkr,
            Bus::Cstk => self.cstkr as u64,
            Bus::Object => self.object,
            Bus::Register => self.rf[self.register_a(i)] as u64,
            Bus::Apc => self.apc as u64,
            Bus::Ap => self.ap as u64,
            Bus::Sp => self.sp as u64,
            Bus::Namarg => self.namarg as u64,
            Bus::Upcor => self.upcor as u64,
            Bus::Q => self.q as u64,
            Bus::Symbol => self.symbol,
            Bus::SymbolHigh => self.symbol >> 32,
            Bus::Device => self.device as u64,
            Bus::Root => self
                .roots
                .as_ref()
                .and_then(|roots| roots.get(self.rf[self.register_a(i)] as usize).copied())
                .unwrap_or(Word::ZERO)
                .bits(),
        }
    }
    pub fn prepare(&self, image: &Image, irq: bool) -> Result<(Self, Option<Command>), u8> {
        let (writes, command) = self.prepare_writes(image, irq)?;
        let mut next = self.clone();
        writes.commit(&mut next, image);
        Ok((next, command))
    }
    /// Prepare local writes without copying stacks, roots, or the register file.
    pub fn prepare_writes(
        &self,
        image: &Image,
        irq: bool,
    ) -> Result<(PendingWrites, Option<Command>), u8> {
        self.prepare_mode(image, irq, false)
    }
    /// Local retirement while LOGIK runs privileged collector microcode.
    /// The caller implements recovery requests and restores the interrupted CPU.
    pub fn prepare_recovery(
        &self,
        image: &Image,
        irq: bool,
    ) -> Result<(Self, Option<Command>), u8> {
        let (writes, command) = self.prepare_recovery_writes(image, irq)?;
        let mut next = self.clone();
        writes.commit(&mut next, image);
        Ok((next, command))
    }
    /// Collector variant of prepare_writes; applies the same privilege checks.
    pub fn prepare_recovery_writes(
        &self,
        image: &Image,
        irq: bool,
    ) -> Result<(PendingWrites, Option<Command>), u8> {
        self.prepare_mode(image, irq, true)
    }
    fn prepare_mode(
        &self,
        image: &Image,
        irq: bool,
        recovering: bool,
    ) -> Result<(PendingWrites, Option<Command>), u8> {
        let i = image
            .code
            .get(self.pc as usize)
            .copied()
            .flatten()
            .ok_or(2u8)?;
        // Keep validation on every fetch: callers can replace control words.
        // Reconstructing all 256 wire bits adds no execution semantics.
        i.validate().map_err(|_| 1u8)?;
        if (i.recovery == Recovery::Collect && (recovering || image.collector_entry.is_none()))
            || (!recovering && !matches!(i.recovery, Recovery::None | Recovery::Collect))
            || (recovering
                && (i.object.is_some()
                    || i.halt
                    || i.seq == Seq::Service
                    || i.sp != Pointer::Hold
                    || i.esp != Address::Hold
                    || i.csp != Pointer::Hold
                    || i.estk != Estk::Hold
                    || i.cstk != Cstk::Hold
                    || i.load_ap
                    || i.apc != Apc::Hold
                    || i.fetch != Fetch::Hold
                    || i.device != Device::None
                    || i.alu == Alu::Float
                    || i.write_root
                    || i.bus == Bus::Root))
            || (i.device != Device::None && self.rf[self.register_a(i)] & 3 != 0)
        {
            return Err(1);
        }
        if (i.write_root || i.bus == Bus::Root) && self.rf[self.register_a(i)] >= 32 {
            return Err(1);
        }
        if i.seq == Seq::Hold {
            let mut pending = PendingWrites::unchanged(self);
            pending.held = true;
            return Ok((pending, None));
        }
        let d = if i.bus == Bus::Root {
            self.roots.as_ref().unwrap_or(&image.roots)[self.rf[self.register_a(i)] as usize].bits()
        } else {
            self.bus(i)
        };
        let literal = if i.subbrch {
            self.namarg as u16
        } else {
            i.branch
        };
        let rb = if i.subrb {
            let shift = if i.reverse_selector { 20 } else { 24 };
            ((self.namarg >> shift) & 15) as u8
        } else {
            i.rb
        };
        let source = |src: Source, reg: u8| match src {
            Source::Register => self.rf[reg as usize],
            Source::Bus => d as u32,
            Source::Estk => self.estkr as u32,
            Source::Q => self.q,
            Source::Branch => literal as i16 as i32 as u32,
        };
        let r = source(i.r, self.register_a(i) as u8);
        let s = source(i.s, rb);
        let cin = match i.carry {
            Carry::Zero => 0,
            Carry::One => 1,
            Carry::ZeroFlag => (self.flags & 1) as u64,
        };
        let mut n = PendingWrites::unchanged(self);
        if i.write_root {
            n.root = Some((
                self.rf[self.register_a(i)] as usize,
                Word::from_bits(d).unwrap(),
            ));
        }
        let (f, carry, overflow) = match i.alu {
            Alu::Add | Alu::Sub | Alu::SubReverse => {
                let (a, b, subtract) = match i.alu {
                    Alu::Add => (r, s, false),
                    Alu::Sub => (r, s, true),
                    _ => (s, r, true),
                };
                let wide = a as u64 + if subtract { (!b) as u64 } else { b as u64 } + cin;
                let signed = if subtract {
                    (a as i32 as i64) - (b as i32 as i64) - 1 + cin as i64
                } else {
                    (a as i32 as i64) + (b as i32 as i64) + cin as i64
                };
                (
                    wide as u32,
                    wide > u32::MAX as u64,
                    !(i32::MIN as i64..=i32::MAX as i64).contains(&signed),
                )
            }
            op => {
                let value = match op {
                    Alu::Float => {
                        if i.precision == Precision::Binary64 {
                            let a = u64::from(r) | (u64::from(self.rf[i.ra as usize + 1]) << 32);
                            let b = u64::from(s) | (u64::from(self.rf[i.rb as usize + 1]) << 32);
                            let (bits, exceptions) =
                                crate::float::evaluate64(i.float, i.rounding, a, b);
                            n.product = bits;
                            n.fp_flags = exceptions;
                            bits as u32
                        } else {
                            let (bits, exceptions) =
                                crate::float::evaluate(i.float, i.rounding, r, s);
                            n.fp_flags = exceptions;
                            bits
                        }
                    }
                    Alu::FloatStatus => self.fp_flags as u32,
                    Alu::Pass => r,
                    Alu::And => r & s,
                    Alu::Or => r | s,
                    Alu::Xor => r ^ s,
                    Alu::Not => !r,
                    Alu::Rotate => r.rotate_left(s & 31),
                    // A multiply only loads the product; its result is zero.
                    Alu::MultiplySigned => {
                        n.product = ((r as i32 as i64) * (s as i32 as i64)) as u64;
                        0
                    }
                    Alu::MultiplyUnsigned => {
                        n.product = r as u64 * s as u64;
                        0
                    }
                    Alu::ProductHigh => (self.product >> 32) as u32,
                    Alu::ProductLow => self.product as u32,
                    _ => unreachable!(),
                };
                (value, false, false)
            }
        };
        let y = match i.shift {
            Shift::None => f,
            Shift::Left => f << 1,
            Shift::Right => f >> 1,
            Shift::ArithmeticRight => ((f as i32) >> 1) as u32,
        };
        let cc = (match i.condition {
            Condition::Always => true,
            Condition::Zero => self.flags & 1 != 0,
            Condition::Sign => self.flags & 2 != 0,
            Condition::Carry => self.flags & 4 != 0,
            Condition::Overflow => self.flags & 8 != 0,
            Condition::CorrectedSign => self.flags & 16 != 0,
            Condition::Symbol => self.symbol == d,
            Condition::Last => self.lastcc,
            Condition::ControlZero => self.cstkr == 0,
            Condition::ObjectOk => true,
            Condition::Interrupt => irq,
            Condition::LowSpace => self.low_space,
            Condition::Pending => self.pending,
            Condition::Attention => irq || self.low_space || self.pending,
        }) ^ i.invert;
        if i.checks_bounds() && i.branch as usize >= CODE_WORDS {
            return Err(2);
        }
        let sequential = self.pc as i64 + 1;
        let mut target = sequential;
        let taken = match i.seq {
            Seq::Jump | Seq::Relative | Seq::Bus | Seq::Return | Seq::Dispatch | Seq::TwoWay => {
                true
            }
            Seq::ConditionalJump
            | Seq::ConditionalRelative
            | Seq::ConditionalBus
            | Seq::ConditionalReturn
            | Seq::ConditionalDispatch
            | Seq::ConditionalMark
            | Seq::SavedReturn => cc,
            _ => false,
        };
        if taken {
            target = match i.seq {
                Seq::Jump | Seq::ConditionalJump => i.branch as i64,
                Seq::Relative | Seq::ConditionalRelative => {
                    self.pc as i64 + (((d << 24) as i64) >> 24)
                }
                Seq::Bus | Seq::ConditionalBus => d as i64,
                Seq::Return | Seq::ConditionalReturn => self.cstkr as i64,
                Seq::Dispatch | Seq::ConditionalDispatch => self.ucar as i64,
                Seq::ConditionalMark => self.mark as i64,
                Seq::TwoWay => {
                    if cc {
                        i.branch as i64
                    } else {
                        self.mark as i64
                    }
                }
                Seq::SavedReturn => self.upcor as i64,
                _ => unreachable!(),
            };
            if i.seq != Seq::SavedReturn {
                n.upcor = sequential as u16;
            }
        }
        if i.halt {
            target = self.pc as i64;
        }
        // Collector Return restores the saved sequencer instead of its target.
        if !(0..CODE_WORDS as i64).contains(&target)
            && !(recovering && i.recovery == Recovery::Return)
        {
            return Err(2);
        }
        n.pc = target as u16;
        let pointer = |old: u32, op: Pointer| -> Result<u32, u8> {
            let value = match op {
                Pointer::Hold => old as i64,
                Pointer::Bus => d as i64,
                Pointer::Increment => old as i64 + 1,
                Pointer::Decrement => old as i64 - 1,
            };
            if !(0..STACK_WORDS as i64).contains(&value) {
                Err(3)
            } else {
                Ok(value as u32)
            }
        };
        n.sp = pointer(self.sp, i.sp)?;
        n.csp = pointer(self.csp, i.csp)?;
        n.esp = match i.esp {
            Address::Hold => self.esp as u64,
            Address::Bus => d,
            Address::Sp => n.sp as u64,
            Address::Argument => self.ap as u64 + literal as u64,
        }
        .try_into()
        .map_err(|_| 3u8)?;
        if n.esp as usize >= STACK_WORDS {
            return Err(3);
        }
        // Accesses use OLD addresses even when this word replaces pointers.
        // Reject malformed public CPU state before indexing either stack.
        if (i.estk != Estk::Hold && self.esp as usize >= STACK_WORDS)
            || (i.cstk != Cstk::Hold && self.csp as usize >= STACK_WORDS)
        {
            return Err(3);
        }
        if i.load_ap {
            if d >= STACK_WORDS as u64 {
                return Err(3);
            }
            n.ap = d as u32;
        }
        let cd = match i.cstk {
            Cstk::Bus => d,
            Cstk::Upcor => self.upcor as u64,
            Cstk::Apc => self.apc as u64,
            Cstk::Ap => self.ap as u64,
            Cstk::Sp => self.sp as u64,
            Cstk::Increment => self.cstkr as u64 + 1,
            Cstk::Decrement => self.cstkr.wrapping_sub(1) as u64,
            _ => 0,
        };
        if cd > 0xffffff {
            return Err(3);
        }
        let apc = match i.apc {
            Apc::Hold => self.apc as u64,
            Apc::Bus => d,
            Apc::Increment => self.apc as u64 + 1,
            Apc::Step => self.apc as u64 + d,
        };
        if apc > 0xffffff {
            return Err(5);
        }
        n.apc = apc as u32;
        if i.wrnam {
            if self.apc as usize >= NAM_WORDS {
                return Err(5);
            }
            n.nam_write = Some((self.apc as usize, d));
        }
        if !recovering && taken && matches!(i.seq, Seq::Dispatch | Seq::ConditionalDispatch) {
            if let Some(value) = n.buffered_operand.take() {
                n.namarg = value;
            }
        }
        if matches!(i.fetch, Fetch::Nam | Fetch::Both) {
            let address = self.apc as usize;
            let word = self
                .nam_writes
                .as_ref()
                .and_then(|writes| writes.get(address).copied().flatten())
                .or_else(|| image.nam.get(address).copied().flatten())
                .ok_or(5u8)?;
            n.opcode = (word >> 30) as usize;
            let operand = (word & 0x3fffffff) as u32;
            if i.ahead {
                n.buffered_operand = Some(operand);
            } else {
                n.namarg = operand;
                n.buffered_operand = None;
            }
        }
        if matches!(i.fetch, Fetch::Map | Fetch::Both) {
            n.ucar = image.map.get(self.opcode).copied().flatten().ok_or(5u8)?;
        }
        if i.mark {
            n.mark = self.pc;
        }
        if i.symbol {
            n.symbol = d;
        }
        n.lastcc = cc;
        match i.pending {
            Pending::Set => n.pending = true,
            Pending::Clear => n.pending = false,
            Pending::None => {}
        }
        if i.write_register {
            n.register = Some((rb as usize, y));
        }
        if i.load_q {
            n.q = y;
        }
        if i.flags {
            let sign = f >> 31 != 0;
            n.flags = (f == 0) as u8
                | ((sign as u8) << 1)
                | ((carry as u8) << 2)
                | ((overflow as u8) << 3)
                | (((sign ^ overflow) as u8) << 4);
        }
        match i.estk {
            Estk::Hold => (),
            Estk::Read => n.estkr = self.estk[self.esp as usize],
            op => {
                let data = match op {
                    Estk::Bus => d,
                    Estk::Alu => y as u64,
                    Estk::Wide => ((d & 255) << 32) | u64::from(y),
                    Estk::Compact => Word::compact(i.compact_code, y).map_err(|_| 1u8)?.bits(),
                    _ => unreachable!(),
                };
                n.estk = Some((self.esp as usize, data));
                n.estkr = data;
            }
        }
        match i.cstk {
            Cstk::Hold => (),
            Cstk::Read => n.cstkr = self.cstk[self.csp as usize],
            _ => {
                n.cstk = Some((self.csp as usize, cd as u32));
                n.cstkr = cd as u32;
            }
        }
        n.halted = i.halt;
        n.service = i.seq == Seq::Service && cc && !i.halt;
        if n.service {
            n.service_code = (i.branch & 15) as u8;
        }
        if i.allocation_dynamic && self.rf[self.register_a(i)] >= (1 << 24) {
            return Err(1);
        }
        let object = i.object.map(|mut c| {
            if i.allocation_dynamic {
                c.alloc_size = self.rf[self.register_a(i)];
            }
            c.data = Word::from_bits(d).unwrap();
            c
        });
        Ok((n, object))
    }
}
