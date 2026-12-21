//! Costs of OBJEKT's resident, transfer, directory, and exchange state machines.
use super::{Estimate, MemoryProfile, Pending};
use rekursiv_asm::{Command, Pager, Status, StoreOp, ID_MASK};
use rekursiv_model::{Model, Outcome};

pub(crate) enum ObjectPath {
    Resident,
    /// Carries the cycles OBJEKT spends finding a free identity.
    Transfer(u64, bool),
    /// Carries the cycles OBJEKT spends scanning resident metadata.
    Directory(u64),
    Exchange,
}
/// FindObject reads the one slot its identity selects. NextObject probes the
/// slots of the following identities and stops at the first exact match.
fn directory_scan(model: &Model, c: Command) -> u64 {
    if c.pager == Pager::FindObject {
        return 1;
    }
    let slots = model.entries.len() as u64;
    let key = c.data.bits() & ID_MASK;
    (1..=slots)
        .find(|step| {
            let probe = key + step;
            model.entries[(probe % slots) as usize]
                .get()
                .is_some_and(|e| e.reference.bits() & ID_MASK == probe)
        })
        .unwrap_or(slots)
}
impl ObjectPath {
    pub(crate) fn capture(model: &Model, c: Command) -> Self {
        match c.pager {
            Pager::Allocate => {
                let skips = model.allocation_skips();
                // A full pager refuses the allocation before RESERVE when a
                // collection is due first.
                let refused = skips == model.entries.len() as u64
                    && model.collect_before_evict
                    && !model.eviction_permitted;
                Self::Transfer(skips, refused)
            }
            Pager::Fetch if c.data.is_reference() && model.resolve(c.data).is_err() => {
                Self::Transfer(0, false)
            }
            Pager::NextObject | Pager::FindObject => Self::Directory(directory_scan(model, c)),
            Pager::Exchange => Self::Exchange,
            _ => Self::Resident,
        }
    }
}
impl Estimate {
    pub(crate) fn invalidate_write(&mut self, model: &Model, c: Command) {
        if self.profile == MemoryProfile::Pages && c.memory == rekursiv_asm::Memory::Write {
            let key = if c.prepared {
                model.state.prepared.reference
            } else if let Some(e) = model.state.selected.get() {
                e.reference
            } else {
                return;
            };
            self.tags[key.bits() as usize & 31] = u64::MAX;
        }
    }
    pub(crate) fn object(
        &mut self,
        path: ObjectPath,
        command: Command,
        outcome: &Outcome,
        asynchronous: bool,
    ) {
        let paged = command.pager != Pager::None;
        let ram = outcome.memory.len() as u64;
        let backing = outcome.store.len() as u64;
        let mut ram_cycles = ram * self.config.ram.cycles();
        if matches!(
            self.profile,
            MemoryProfile::Words | MemoryProfile::Forward | MemoryProfile::EarlyForward
        ) {
            let mask = self.tags.len() - 1;
            for event in &outcome.memory {
                let tag = &mut self.tags[event.address as usize & mask];
                if !event.write && *tag == u64::from(event.address) {
                    self.work.memory_hits += 1;
                    if self.config.ram.response_cycles > 1 {
                        ram_cycles -= 1;
                    }
                }
                *tag = u64::from(event.address);
            }
        }
        let backing_cycles = backing * self.config.backing.cycles();
        self.work.ram_requests += ram;
        self.work.ram_cycles += ram_cycles;
        self.work.backing_requests += backing;
        self.work.backing_cycles += backing_cycles;
        // Each engine serializes its RAM and backing requests. Their sum is
        // sufficient here; Outcome does not promise cross-channel ordering.
        let mut service = 1 + ram_cycles + backing_cycles; // final response edge
                                                           // A command that pages a key waits one cycle for the pager table.
                                                           // Commands on the selected or prepared object read registers only.
        service += u64::from(paged);
        let status = outcome.response.status;
        if self.profile == MemoryProfile::Pages {
            if !matches!(path, ObjectPath::Resident) {
                // Conservatively discard metadata across transfers and exchange.
                self.tags.fill(u64::MAX);
            } else if command.pager == Pager::Fetch
                && command.data.is_reference()
                && status == Status::Ok
            {
                let tag = &mut self.tags[command.data.bits() as usize & 31];
                if *tag == command.data.bits() {
                    self.work.memory_hits += 1;
                    service -= 1;
                }
                *tag = command.data.bits();
            }
        }
        let approximate = !matches!(status, Status::Ok | Status::OutOfSpace);
        match &path {
            // Resident RAM completion is forwarded directly to LOGIK. A
            // stalled consumer retains the reply in RESPONSE in the RTL;
            // this estimator assumes no response-consumption backpressure.
            ObjectPath::Resident if ram != 0 => {
                service -= 1;
                if matches!(
                    self.profile,
                    MemoryProfile::Early | MemoryProfile::EarlyForward
                ) && !paged
                {
                    self.work.memory_hits += 1;
                    service -= 1;
                }
            }
            ObjectPath::Resident => (),
            ObjectPath::Transfer(skips, refused) => {
                service += skips - u64::from(*refused);
                // RESERVE and DONE/publication, plus one initial FILL.
                // Subsequent words go directly to WRITE (allocation) or
                // GET (refill). Victim reads are distinct.
                service += 2;
                if status == Status::Ok {
                    service += 1;
                }
            }
            ObjectPath::Directory(scan) => {
                service += 1; // DONE/publication
                if !matches!(status, Status::BadCommand | Status::BadValue) {
                    service += *scan + 1; // resident scan, then engine start
                }
            }
            ObjectPath::Exchange => {
                // SELECT_META for each key, then DONE/publication. Equal keys
                // exit after the first selection, before opening a save batch.
                // One more to drop the second resident entry after the batch.
                service += 3 + u64::from(outcome.store.iter().any(|r| r.op == StoreOp::BeginBatch));
            }
        }
        self.work.approximate_objects += u64::from(approximate);
        // LOGIK offers every command from EXECUTE. A launched command
        // retires there; a blocking one waits for its reply.
        if asynchronous {
            debug_assert!(self.pending.is_none());
            self.pending = Some(Pending {
                start: self.cycles.total(),
                service,
                read: matches!(path, ObjectPath::Resident)
                    && command.memory == rekursiv_asm::Memory::Read,
                forwarded: matches!(path, ObjectPath::Resident) && ram != 0,
            });
            self.work.async_service += service;
        } else {
            self.cycles.object_wait += service;
        }
    }
}
