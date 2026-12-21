//! Native instruction-level executor for the same microcode used by LOGIK.
//!
//! OBJEKT commands use architectural semantics; external device requests use
//! the shared peripheral model. No guest bytecode, primitive, or class dispatch
//! occurs here. Recovery executes ordinary control-store instructions against
//! a maintenance datapath, independently of the model's collect_ram oracle.
use eyre::{ensure, Result};
use rekursiv_asm::{
    processor::{Device as Io, Recovery, Seq},
    Command, Pager, Response, Status, Word,
};
use rekursiv_devices::{Device, Request};
use rekursiv_model::{
    processor::{Image, Processor, CODE_WORDS, STACK_WORDS},
    Model,
};
pub mod boot;
pub mod graphics;
pub mod metrics;
pub mod presentation;
mod recovery;
mod scalar;
pub mod timing;
use recovery::RecoveryState;
use scalar::ScalarInstruction;

mod execution;
use execution::Writes;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Step {
    Retired,
    RecoveryEntered,
    RecoveryReturned,
    Held,
    Halted,
    Service(u8),
}
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Statistics {
    pub retired: u64,
    /// Successful mutator retirements at the configured guest dispatch boundary.
    /// Counts dispatched bytecodes, not completed methods or primitive work.
    pub guest_bytecodes: u64,
    pub collector_retired: u64,
    pub collections: u64,
    pub object_commands: u64,
    pub device_requests: u64,
    pub objekt: metrics::ObjectStatistics,
}
impl Statistics {
    /// Retired mutator plus collector instructions per elapsed second. Hold
    /// steps and entry/return transitions do not retire a microinstruction.
    pub fn instructions_per_second(&self, elapsed: std::time::Duration) -> f64 {
        if elapsed.is_zero() {
            0.0
        } else {
            (self.retired as f64 + self.collector_retired as f64) / elapsed.as_secs_f64()
        }
    }
    /// Guest bytecodes dispatched per second, using the same time basis as the
    /// microinstruction rate. Returns zero for a zero-length interval.
    pub fn bytecodes_per_second(&self, elapsed: std::time::Duration) -> f64 {
        if elapsed.is_zero() {
            0.0
        } else {
            self.guest_bytecodes as f64 / elapsed.as_secs_f64()
        }
    }
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Fault {
    pub pc: u16,
    pub code: u8,
    pub status: Option<Status>,
}
impl std::fmt::Display for Fault {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "processor fault {} at micro-PC {} (object status {:?})",
            self.code, self.pc, self.status
        )
    }
}
impl std::error::Error for Fault {}

pub struct Machine {
    image: Image,
    pub cpu: Processor,
    pub objekt: Model,
    pub devices: Device,
    pub stats: Statistics,
    /// Optional detailed observations; leave disabled for normal execution.
    pub objekt_metrics_enabled: bool,
    /// Optional ordered RAM requests, including transfers and collector work.
    /// Retain addresses and direction only. Does not include bootstrap.
    pub memory_trace: Option<Vec<(u32, bool)>>,
    pub fault: Option<Fault>,
    // The cycle-independent executor can finish RAM immediately, but keeps the
    // reply private until the same architectural barrier as LOGIK. Guest work
    // still executes from the shared microcode; this is not a host primitive.
    pending_object: Option<Response>,
    recovery: Option<RecoveryState>,
    retry_irq: Option<bool>,
    // image_mut marks caches dirty before exposing a mutable reference. Public
    // execution entry points refresh them once, before borrowing cached code.
    // Collector decoding also checks its restricted instruction subset.
    code_dirty: bool,
    guest_dispatch_pc: Option<u16>,
    scalar_code: Vec<Option<ScalarInstruction>>,
    recovery_code: Vec<Option<ScalarInstruction>>,
    cycle_estimate: Option<timing::Estimate>,
}
impl Machine {
    pub fn new(
        image: Image,
        entry: u16,
        pager_entries: usize,
        memory_words: usize,
    ) -> Result<Self> {
        ensure!(
            pager_entries.is_power_of_two() && (2..=65536).contains(&pager_entries),
            "invalid pager capacity"
        );
        ensure!(
            (2..=1 << 24).contains(&memory_words) && memory_words.is_multiple_of(2),
            "RAM must contain an even number of words, between 2 and 2^24"
        );
        ensure!(
            image.code.get(entry as usize).is_some_and(Option::is_some),
            "entry is not populated"
        );
        let mut objekt = Model::new(pager_entries, memory_words);
        if image.collector_entry.is_some() {
            objekt.allocation_limit = memory_words as u32 / 2;
            objekt.collect_before_evict = true;
        }
        let cpu = Processor {
            pc: entry,
            roots: Some(image.roots),
            ..Default::default()
        };
        let scalar_code = image
            .code
            .iter()
            .map(|i| i.and_then(ScalarInstruction::decode))
            .collect();
        let recovery_code = image
            .code
            .iter()
            .map(|i| i.and_then(ScalarInstruction::decode_recovery))
            .collect();
        Ok(Self {
            image,
            cpu,
            objekt,
            devices: Device::default(),
            stats: Statistics::default(),
            objekt_metrics_enabled: false,
            memory_trace: None,
            fault: None,
            pending_object: None,
            recovery: None,
            retry_irq: None,
            scalar_code,
            recovery_code,
            code_dirty: false,
            guest_dispatch_pc: None,
            cycle_estimate: None,
        })
    }
    /// Read the loaded image without invalidating instruction caches.
    pub fn image(&self) -> &Image {
        &self.image
    }
    /// Refresh decoded instructions before resuming after an image edit.
    pub fn image_mut(&mut self) -> &mut Image {
        self.code_dirty = true;
        &mut self.image
    }
    #[cold]
    fn refresh_code(&mut self) {
        self.scalar_code = self
            .image
            .code
            .iter()
            .map(|i| i.and_then(ScalarInstruction::decode))
            .collect();
        self.recovery_code = self
            .image
            .code
            .iter()
            .map(|i| i.and_then(ScalarInstruction::decode_recovery))
            .collect();
        self.code_dirty = false;
    }
    /// Count successful mutator retirements at a guest-defined dispatch boundary.
    /// Configure before execution. The loader supplies the
    /// address; the executor has no knowledge of language opcodes or layouts.
    pub fn enable_guest_counter(&mut self, pc: u16) -> Result<()> {
        ensure!(
            self.stats.retired == 0 && self.stats.collector_retired == 0 && !self.recovering(),
            "configure guest counting before execution"
        );
        ensure!(
            self.image
                .code
                .get(usize::from(pc))
                .is_some_and(Option::is_some),
            "guest dispatch boundary must name an installed control word"
        );
        self.guest_dispatch_pc = Some(pc);
        Ok(())
    }
    /// Whether a loader configured a guest bytecode dispatch counter.
    pub fn guest_counter_enabled(&self) -> bool {
        self.guest_dispatch_pc.is_some()
    }

    /// Enable passive hardware cycle estimates before the first execution step.
    /// Bootstrap is excluded. Timing never changes architectural device clocks.
    pub fn enable_cycle_estimate(&mut self, config: timing::Config) -> Result<()> {
        self.enable_memory_estimate(config, timing::MemoryProfile::Baseline)
    }
    /// Estimate the selected board memory experiment on the same workload.
    pub fn enable_memory_estimate(
        &mut self,
        config: timing::Config,
        profile: timing::MemoryProfile,
    ) -> Result<()> {
        config.validate()?;
        ensure!(
            self.stats.retired == 0
                && self.stats.collector_retired == 0
                && self.stats.object_commands == 0
                && self.recovery.is_none()
                && self.fault.is_none()
                && self.cycle_estimate.is_none(),
            "enable cycle estimates once, before execution"
        );
        let mut estimate = timing::Estimate::new(config);
        estimate.profile(profile);
        self.cycle_estimate = Some(estimate);
        Ok(())
    }
    /// Read timing counters without draining outstanding asynchronous work.
    pub fn cycle_estimate(&self) -> Option<&timing::Estimate> {
        self.cycle_estimate.as_ref()
    }
    fn estimate_local(&mut self, count: u64) {
        if let Some(timing) = &mut self.cycle_estimate {
            timing.local(count, self.recovery.is_some());
        }
    }
    pub fn recovering(&self) -> bool {
        self.recovery.is_some()
    }
    pub fn resume(&mut self) -> Result<()> {
        ensure!(
            self.cpu.service && self.fault.is_none(),
            "resume requires a service break without a fault"
        );
        self.cpu.service = false;
        Ok(())
    }
    #[cold]
    #[inline(never)]
    fn fail(&mut self, code: u8, status: Option<Status>) -> Fault {
        // Failed recovery restores the interrupted context. It does not publish
        // an incomplete relocation plan or retire the failed instruction.
        if let Some(gc) = self.recovery.take() {
            self.cpu = gc.saved;
        }
        let fault = Fault {
            pc: self.cpu.pc,
            code,
            status,
        };
        self.cpu.halted = true;
        self.fault = Some(fault);
        fault
    }
    /// Execute at most `budget` calls to the microinstruction executor.
    /// Use `step` for tracing or breakpoints that inspect every retirement.
    pub fn run_steps(&mut self, budget: u64) -> Result<u64> {
        if self.code_dirty {
            self.refresh_code();
        }
        for step in 0..budget {
            if matches!(self.step_inner()?, Step::Halted | Step::Service(_)) {
                return Ok(step + 1);
            }
        }
        Ok(budget)
    }
    pub fn step(&mut self) -> Result<Step> {
        if self.code_dirty {
            self.refresh_code();
        }
        self.step_inner()
    }
    fn step_inner(&mut self) -> Result<Step> {
        if let Some(fault) = self.fault {
            return Err(fault.into());
        }
        if self.cpu.halted {
            return Ok(Step::Halted);
        }
        if self.cpu.service {
            return Ok(Step::Service(self.cpu.service_code));
        }
        let instruction = self.image.code.get(self.cpu.pc as usize).copied().flatten();
        if instruction.is_none_or(|i| i.object_barrier()) {
            self.join_object(instruction.and_then(|i| i.object))?;
        }
        let instruction = instruction.ok_or_else(|| {
            self.estimate_local(1);
            self.fail(2, None)
        })?;
        if self.recovery.is_some() && instruction.recovery == Recovery::Return {
            self.estimate_local(1);
            // Validate even the return word; it cannot smuggle a stack write or
            // a device operation into the frozen mutator state.
            self.cpu
                .prepare_recovery_writes(&self.image, false)
                .map_err(|code| self.fail(code, None))?;
            if !self.recovery.as_ref().unwrap().committed {
                return Err(self.fail(1, None).into());
            }
            let gc = self.recovery.take().unwrap();
            self.cpu = gc.saved;
            self.retry_irq = Some(gc.irq);
            self.stats.collections += 1;
            self.devices.tick_idle()?;
            return Ok(Step::RecoveryReturned);
        }
        let irq = self.retry_irq.unwrap_or_else(|| {
            self.devices
                .events
                .as_ref()
                .is_some_and(|e| e.status() != 0)
        });
        // A retried instruction keeps the conditions of its first issue.
        if self.retry_irq.is_none() {
            self.cpu.low_space = self.objekt.low_space();
        }
        let mut next = Writes::default();
        let prepared = execution::prepare(self, irq, &mut next);
        let command = match prepared {
            Ok(p) => p,
            Err(code) => {
                self.join_object(None)?;
                self.estimate_local(1);
                return Err(self.fail(code, None).into());
            }
        };
        self.estimate_local(1);
        if instruction.recovery == Recovery::Collect && self.retry_irq.is_none() {
            self.enter_recovery(None, irq)?;
            self.devices.tick_idle()?;
            return Ok(Step::RecoveryEntered);
        }
        if instruction.seq == Seq::Hold {
            self.devices.tick_idle()?;
            return Ok(Step::Held);
        }
        if let Some(timing) = &mut self.cycle_estimate {
            timing.instruction(instruction, self.recovery.is_some());
        }
        if !matches!(instruction.recovery, Recovery::None | Recovery::Collect) {
            let data = Word::from_bits(self.cpu.bus(instruction))?;
            let before_commit = (self.objekt_metrics_enabled
                && instruction.recovery == Recovery::Commit)
                .then(|| {
                    (
                        self.objekt.body_cursor,
                        self.objekt.allocation_limit,
                        self.objekt.entries.iter().flatten().count(),
                    )
                });
            if instruction.recovery == Recovery::Commit {
                if let Some(timing) = &mut self.cycle_estimate {
                    timing.tags.fill(u64::MAX);
                }
            }
            let result = self
                .recovery
                .as_mut()
                .unwrap()
                .execute(
                    instruction.recovery,
                    data,
                    &mut self.objekt,
                    self.memory_trace.as_mut(),
                )
                .map_err(|status| self.fail(4, Some(status)))?;
            if let Some(timing) = &mut self.cycle_estimate {
                match instruction.recovery {
                    // A declined BeginMinor answers without walking the table.
                    Recovery::BeginMinor if result == Word::ZERO => {}
                    Recovery::Begin | Recovery::BeginMinor | Recovery::Commit => {
                        timing.table_walk(self.objekt.entries.len() as u64);
                    }
                    Recovery::NextMarked => {
                        timing.table_walk(self.recovery.as_ref().unwrap().scanned);
                    }
                    _ => {}
                }
            }
            if self.objekt_metrics_enabled {
                match instruction.recovery {
                    Recovery::ReadBody => self.stats.objekt.gc_reads += 1,
                    Recovery::WriteBody => self.stats.objekt.gc_writes += 1,
                    _ => {}
                }
            }
            if let Some((cursor, limit, entries)) = before_commit {
                let half = self.objekt.memory.len() as u32 / 2;
                let old_used = cursor - (limit - half);
                let new_used = self.objekt.body_cursor - (self.objekt.allocation_limit - half);
                self.stats.objekt.gc_reclaimed_words +=
                    u64::from(old_used.saturating_sub(new_used));
                self.stats.objekt.gc_discarded_entries +=
                    (entries - self.objekt.entries.iter().flatten().count()) as u64;
            }
            next.object(result.bits());
        }
        if let Some(command) = command {
            self.stats.object_commands += 1;
            let response = if self.objekt_metrics_enabled
                || self.cycle_estimate.is_some()
                || self.memory_trace.is_some()
            {
                let before = self
                    .objekt_metrics_enabled
                    .then(|| metrics::Observation::capture(&self.objekt, command));
                let path = self
                    .cycle_estimate
                    .as_ref()
                    .map(|_| timing::ObjectPath::capture(&self.objekt, command));
                let outcome = self.observed_command(command);
                if let Some(before) = before {
                    self.stats
                        .objekt
                        .observe(command, before, &outcome, &self.objekt);
                }
                if let Some(path) = path {
                    // A launched Fetch that misses replies Miss, and LOGIK
                    // replays it as a blocking Fetch at the join.
                    let miss = instruction.launches()
                        && command.pager == rekursiv_asm::Pager::Fetch
                        && !matches!(path, timing::ObjectPath::Resident);
                    let timing = self.cycle_estimate.as_mut().unwrap();
                    if miss {
                        timing.speculative_miss();
                    }
                    timing.object(path, command, &outcome, instruction.launches() && !miss);
                }
                outcome.response
            } else {
                self.objekt.execute_response(command, false)
            };
            // A read through an invalidated stream replies Miss. LOGIK fetches
            // the stream's object, which re-aims the stream, and reissues the
            // read; a collection the Fetch needs retries the whole word.
            let response = if response.status == Status::Miss && command.stream {
                let fetch = Command {
                    pager: Pager::Fetch,
                    stream: true,
                    data: self.objekt.state.stream.reference,
                    ..Command::default()
                };
                let path = self
                    .cycle_estimate
                    .as_ref()
                    .map(|_| timing::ObjectPath::capture(&self.objekt, fetch));
                let outcome = self.observed_command(fetch);
                if let Some(path) = path {
                    let timing = self.cycle_estimate.as_mut().unwrap();
                    timing.speculative_miss();
                    timing.object(path, fetch, &outcome, false);
                }
                if outcome.response.status == Status::OutOfSpace
                    && self.image.collector_entry.is_some()
                    && self.retry_irq.is_none()
                {
                    self.enter_recovery(Some(fetch), irq)?;
                    self.devices.tick_idle()?;
                    return Ok(Step::RecoveryEntered);
                }
                if outcome.response.status != Status::Ok {
                    return Err(self.fail(4, Some(outcome.response.status)).into());
                }
                let path = self
                    .cycle_estimate
                    .as_ref()
                    .map(|_| timing::ObjectPath::capture(&self.objekt, command));
                let outcome = self.observed_command(command);
                if let Some(path) = path {
                    let timing = self.cycle_estimate.as_mut().unwrap();
                    timing.object(path, command, &outcome, false);
                }
                outcome.response
            } else {
                response
            };
            if response.status == Status::OutOfSpace
                && self.image.collector_entry.is_some()
                && self.retry_irq.is_none()
                && matches!(command.pager, Pager::Allocate | Pager::Fetch)
            {
                self.enter_recovery(Some(command), irq)?;
                self.devices.tick_idle()?;
                return Ok(Step::RecoveryEntered);
            }
            // Charge implicit launches to the timing model even on an immediate reply.
            if instruction.object_async {
                self.pending_object = Some(response);
            } else if response.status == Status::BoundsError && instruction.checks_bounds() {
                next = Writes::General(self.cpu.bounds_branch(instruction));
            } else if response.status != Status::Ok {
                return Err(self.fail(4, Some(response.status)).into());
            } else {
                next.object(response.data.bits());
            }
        }
        if instruction.device != Io::None {
            let request = Request {
                address: self.cpu.rf[self.cpu.register_a(instruction)],
                write: instruction.device == Io::Write,
                data: if instruction.device == Io::Write {
                    self.cpu.bus(instruction) as u32
                } else {
                    0
                },
            };
            // Device delays advance external time while local retirement stays
            // frozen. IRQ is sampled above and does not change a pending branch.
            loop {
                let ready = self.devices.ready();
                self.devices.tick(Some(request), false)?;
                if ready {
                    break;
                }
            }
            loop {
                let reply = self.devices.response();
                self.devices.tick(None, true)?;
                if let Some(reply) = reply {
                    if reply.error {
                        return Err(self.fail(6, None).into());
                    }
                    next.device(reply.data);
                    break;
                }
            }
            self.stats.device_requests += 1;
        } else {
            self.devices.tick_idle()?;
        }
        let retired_pc = self.cpu.pc;
        next.commit(&mut self.cpu, &self.image, instruction);
        if self.recovering() {
            self.stats.collector_retired += 1;
        } else {
            self.stats.retired += 1;
            if self.guest_dispatch_pc == Some(retired_pc) {
                self.stats.guest_bytecodes += 1;
            }
            self.retry_irq = None;
        }
        Ok(Step::Retired)
    }
    fn observed_command(&mut self, command: Command) -> rekursiv_model::Outcome {
        if let Some(timing) = &mut self.cycle_estimate {
            timing.invalidate_write(&self.objekt, command);
        }
        let outcome = self.objekt.execute(command, false);
        if let Some(trace) = &mut self.memory_trace {
            trace.extend(outcome.memory.iter().map(|e| (e.address, e.write)));
        }
        outcome
    }

    fn join_object(&mut self, issues: Option<Command>) -> Result<()> {
        if let Some(timing) = &mut self.cycle_estimate {
            timing.join(issues);
        }
        if let Some(response) = self.pending_object.take() {
            if response.status != Status::Ok {
                return Err(self.fail(4, Some(response.status)).into());
            }
            self.cpu.object = response.data.bits();
        }
        Ok(())
    }
    #[cold]
    #[inline(never)]
    fn enter_recovery(&mut self, command: Option<Command>, irq: bool) -> Result<()> {
        // Proactive collection has no pending transfer, required allocation,
        // or extra class root. It uses the same collector instructions.
        let (needed, needed_class) = if let Some(command) = command {
            if command.pager == Pager::Fetch {
                let r = self
                    .objekt
                    .store
                    .records
                    .get(&command.data.identity()?)
                    .ok_or(Status::InvalidReference)?;
                (r.body.len() as u32, r.class)
            } else {
                (command.alloc_size, command.data)
            }
        } else {
            (0, Word::ZERO)
        };
        let mut roots = vec![Word::ZERO; 20 + STACK_WORDS + 2 * CODE_WORDS + 32];
        roots[..8].copy_from_slice(&self.objekt.state.vr);
        if let Some(e) = self.objekt.state.selected.get() {
            roots[8] = e.reference;
            roots[9] = e.class;
        }
        for n in 0..4 {
            roots[10 + n] = self.objekt.classes[n].unwrap_or(Word::ZERO);
        }
        roots[14] = command.map_or(Word::ZERO, |c| c.data);
        roots[15] = command.and_then(|c| c.expected_type).unwrap_or(Word::ZERO);
        roots[16] = Word::from_bits(self.cpu.estkr)?;
        roots[17] = Word::from_bits(self.cpu.symbol)?;
        roots[18] = Word::from_bits(self.cpu.object)?;
        roots[19] = needed_class;
        for n in 0..=self.cpu.sp as usize {
            roots[20 + n] = Word::from_bits(self.cpu.estk[n])?;
        }
        for (n, instruction) in self.image.code.iter().enumerate() {
            if let Some(i) = instruction {
                roots[20 + STACK_WORDS + 2 * n] = i.data;
                roots[20 + STACK_WORDS + 2 * n + 1] =
                    i.object.and_then(|c| c.expected_type).unwrap_or(Word::ZERO);
            }
        }
        roots[20 + STACK_WORDS + 2 * CODE_WORDS..]
            .copy_from_slice(&self.cpu.roots.unwrap_or(self.image.roots));
        self.recovery = Some(RecoveryState::new(
            self.cpu.clone(),
            irq,
            roots,
            needed,
            command.is_none(),
            &self.objekt,
        ));
        self.cpu.pc = self.image.collector_entry.unwrap();
        if self.objekt_metrics_enabled {
            match command.map(|c| c.pager) {
                Some(Pager::Allocate) => self.stats.objekt.gc_allocation += 1,
                Some(Pager::Fetch) => self.stats.objekt.gc_refill += 1,
                _ => self.stats.objekt.gc_explicit += 1,
            }
        }
        Ok(())
    }
}
