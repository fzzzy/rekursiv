//! Loading and observing an autonomous RTL processor. The host does not choose its next instruction.
use crate::{Harness, Result};
use eyre::{ensure, eyre};
use rekursiv_asm::{Ports, Status, Word};
use rekursiv_model::processor::{Image, Processor, STACK_WORDS};

impl Harness<'_> {
    pub(super) fn processor_host_access(&mut self) -> Result<()> {
        ensure!(
            self.rtl.cpu_halted_o != 0 || self.rtl.cpu_service_o != 0,
            "host access requires a halted processor or service break"
        );
        self.rtl.cpu_enable_i = 0;
        Ok(())
    }
    pub fn processor_roots(&mut self) -> Result<Vec<Word>> {
        ensure!(
            self.rtl.cpu_halted_o != 0 || self.rtl.cpu_service_o != 0,
            "processor roots require a stopped processor"
        );
        let mut words = vec![
            Word::from_bits(self.rtl.cpu_estkr_o)?,
            Word::from_bits(self.rtl.cpu_symbol_o)?,
            Word::from_bits(self.rtl.cpu_object_o)?,
        ];
        for address in 0..STACK_WORDS {
            self.rtl.cpu_dbg_addr_i = address as u16;
            self.rtl.eval();
            if address < 32 {
                words.push(Word::from_bits(self.rtl.cpu_dbg_root_o)?);
            }
            if address <= self.rtl.cpu_sp_o as usize {
                words.push(Word::from_bits(self.rtl.cpu_dbg_estk_o)?);
            }
        }
        // Control-store reads are registered: clock once per address. The
        // processor is stopped, so the extra cycles change no machine state.
        for address in 0..rekursiv_model::processor::CODE_WORDS {
            self.rtl.cpu_dbg_addr_i = address as u16;
            self.tick()?;
            self.rtl.eval();
            if self.rtl.cpu_dbg_code_valid_o != 0 {
                words.push(Word::from_bits(self.rtl.cpu_dbg_code_data_o)?);
                words.push(Word::from_bits(self.rtl.cpu_dbg_code_type_o)?);
            }
        }
        Ok(words)
    }
    pub fn resume_processor(&mut self) -> Result<()> {
        ensure!(
            self.rtl.cpu_service_o != 0
                && self.recovery_job.is_none()
                && self.rtl.dbg_maintenance_o == 0,
            "processor cannot resume outside a completed service break"
        );
        self.rtl.cpu_enable_i = 1;
        self.rtl.cpu_resume_i = 1;
        self.tick()?;
        self.rtl.cpu_resume_i = 0;
        Ok(())
    }

    pub fn load_processor(&mut self, image: &Image) -> Result<()> {
        ensure!(
            self.rtl.cpu_halted_o != 0,
            "processor must be halted before programming"
        );
        self.rtl.cpu_enable_i = 0;
        self.rtl.cmd_valid_i = 0;
        self.rtl.svc_valid_i = 0;
        self.rtl.cpu_gc_enable_i = image.collector_entry.is_some() as u8;
        if image.collector_entry.is_some() {
            self.oracle.allocation_limit = self.backing.len() as u32 / 2;
            self.oracle.collect_before_evict = true;
        }
        self.rtl.cpu_gc_entry_i = image.collector_entry.unwrap_or(0);
        for (address, word) in image.roots.iter().enumerate() {
            self.program_lane(3, address, 0, word.bits() as u32)?;
            self.program_lane(3, address, 1, (word.bits() >> 32) as u32)?;
        }
        for (address, instruction) in image.code.iter().enumerate() {
            if let Some(i) = instruction {
                for (lane, data) in i.encode()?.into_iter().enumerate() {
                    self.program_lane(0, address, lane, data)?;
                }
            }
        }
        for (address, word) in image.nam.iter().enumerate() {
            if let Some(word) = word {
                self.program_lane(1, address, 0, *word as u32)?;
                self.program_lane(1, address, 1, (*word >> 32) as u32)?;
            }
        }
        for (address, target) in image.map.iter().enumerate() {
            if let Some(target) = target {
                self.program_lane(2, address, 0, *target as u32)?;
            }
        }
        Ok(())
    }
    pub fn program_lane(
        &mut self,
        space: u8,
        address: usize,
        lane: usize,
        data: u32,
    ) -> Result<()> {
        ensure!(
            address <= u16::MAX as usize && lane < 8 && space < 4,
            "invalid programming address"
        );
        self.wait_for_programming()?;
        self.rtl.cpu_boot_space_i = space;
        self.rtl.cpu_boot_addr_i = address as u16;
        self.rtl.cpu_boot_lane_i = lane as u8;
        self.rtl.cpu_boot_data_i = data;
        self.rtl.cpu_boot_valid_i = 1;
        self.rtl.eval();
        ensure!(
            self.rtl.cpu_boot_ready_o != 0,
            "programming interface unavailable"
        );
        self.tick()?;
        self.rtl.cpu_boot_valid_i = 0;
        Ok(())
    }
    /// After reset the control store clears its lane-valid bits, one word per
    /// cycle; programming and start wait until that sweep has finished.
    fn wait_for_programming(&mut self) -> Result<()> {
        ensure!(
            self.rtl.cpu_halted_o != 0,
            "processor must be halted before programming"
        );
        for _ in 0..=rekursiv_model::processor::CODE_WORDS {
            self.rtl.cpu_boot_valid_i = 0;
            self.rtl.cpu_start_i = 0;
            self.rtl.eval();
            if self.rtl.cpu_boot_ready_o != 0 {
                return Ok(());
            }
            self.tick()?;
        }
        Err(eyre!("control store did not finish clearing"))
    }
    pub fn start_processor(&mut self, entry: u16) -> Result<()> {
        ensure!(self.rtl.cpu_halted_o != 0, "processor is already active");
        self.wait_for_programming()?;
        self.rtl.cpu_enable_i = 1;
        self.rtl.cpu_entry_i = entry;
        self.rtl.cpu_start_i = 1;
        self.tick()?;
        self.rtl.cpu_start_i = 0;
        Ok(())
    }
    pub fn processor_ports(&self) -> Ports {
        Ports {
            pager: self.rtl.cpu_pager_o,
            index: self.rtl.cpu_index_o,
            register: self.rtl.cpu_register_o,
            memory: self.rtl.cpu_memory_o,
            prepare: self.rtl.cpu_prepare_o,
            prepared: self.rtl.cpu_prepared_o,
            read: self.rtl.cpu_read_o,
            load_vr: self.rtl.cpu_load_vr_o,
            vr: self.rtl.cpu_vr_o,
            alloc_size: self.rtl.cpu_alloc_size_o,
            alloc_scan: self.rtl.cpu_alloc_scan_o,
            speculative: self.rtl.cpu_speculative_o,
            stream: self.rtl.cpu_stream_o,
            advance: self.rtl.cpu_advance_o,
            data: self.rtl.cpu_data_o,
            check_type: self.rtl.cpu_check_type_o,
            expected_type: self.rtl.cpu_expected_type_o,
        }
    }
    pub fn compare_processor(&mut self, p: &Processor) -> Result<()> {
        let a = &self.rtl;
        ensure!(a.cpu_device_result_o == p.device, "device result mismatch");
        ensure!(
            (a.cpu_pc_o, a.cpu_upcor_o, a.cpu_mark_o, a.cpu_ucar_o)
                == (p.pc, p.upcor, p.mark, p.ucar),
            "sequencer mismatch: RTL pc={}, model pc={}",
            a.cpu_pc_o,
            p.pc
        );
        ensure!(
            (
                a.cpu_sp_o,
                a.cpu_esp_o,
                a.cpu_csp_o,
                a.cpu_ap_o,
                a.cpu_apc_o
            ) == (p.sp, p.esp, p.csp, p.ap, p.apc),
            "processor pointer mismatch at {}",
            p.pc
        );
        ensure!(
            (a.cpu_estkr_o, a.cpu_cstkr_o, a.cpu_symbol_o, a.cpu_object_o)
                == (p.estkr, p.cstkr, p.symbol, p.object),
            "cached word mismatch at {}: RTL {:?}, model {:?}",
            p.pc,
            (a.cpu_estkr_o, a.cpu_cstkr_o, a.cpu_symbol_o, a.cpu_object_o),
            (p.estkr, p.cstkr, p.symbol, p.object)
        );
        ensure!(
            (
                a.cpu_q_o,
                a.cpu_product_o,
                a.cpu_flags_o,
                a.cpu_lastcc_o != 0,
                a.cpu_pending_o != 0
            ) == (p.q, p.product, p.flags, p.lastcc, p.pending),
            "arithmetic mismatch at {}",
            p.pc
        );
        ensure!(
            a.cpu_namarg_o == p.namarg
                && (a.cpu_halted_o != 0) == p.halted
                && (a.cpu_service_o != 0) == p.service,
            "processor execution state mismatch"
        );
        ensure!(
            a.cpu_fp_flags_o == p.fp_flags,
            "floating-point exception flags mismatch"
        );
        if p.service {
            ensure!(
                a.cpu_service_code_o == p.service_code,
                "service code mismatch"
            );
        }
        for j in 0..STACK_WORDS {
            self.rtl.cpu_dbg_addr_i = j as u16;
            self.rtl.eval();
            ensure!(
                self.rtl.cpu_dbg_estk_o == p.estk[j] && self.rtl.cpu_dbg_cstk_o == p.cstk[j],
                "stack slot {j} mismatch"
            );
            if let Some(roots) = p.roots.as_ref().filter(|roots| j < roots.len()) {
                ensure!(
                    self.rtl.cpu_dbg_root_o == roots[j].bits(),
                    "explicit root {j} mismatch"
                );
            }
            if j < 16 {
                ensure!(
                    self.rtl.cpu_dbg_rf_o == p.rf[j],
                    "register {j} mismatch: {} != {}",
                    self.rtl.cpu_dbg_rf_o,
                    p.rf[j]
                );
            }
        }
        Ok(())
    }
    /// Run until halt or a service break, checking every retirement and OBJEKT transaction.
    pub fn run_processor(
        &mut self,
        image: &Image,
        model: &mut Processor,
        limit: usize,
    ) -> Result<usize> {
        self.run_processor_observed(image, model, limit, |_, _| Ok(()))
    }

    /// Observe checked retirements without handing execution to the observer.
    /// The immutable harness exposes device state and transaction history only;
    /// an observer cannot inject commands or choose the next microinstruction.
    pub fn run_processor_observed(
        &mut self,
        image: &Image,
        model: &mut Processor,
        limit: usize,
        mut observe: impl FnMut(&Self, &Processor) -> Result<()>,
    ) -> Result<usize> {
        let mut retired = 0;
        let mut candidate = None;
        let mut expected_object = None;
        let mut transaction_start = (0, 0, 0);
        let mut response = None;
        let mut launched = false;
        let mut accepted_ports = None;
        // A launched command whose reply arrives as its barrier issues the next.
        let mut retiring = None;
        // A launched command that can miss, awaiting its reply, and the replay
        // of one that missed, which runs before its barrier.
        let mut launched_fetch: Option<Replayable> = None;
        let mut replay: Option<Replay> = None;
        let mut replaying = false;
        let mut device_response = None;
        let mut wait = 0u32;
        let mut from_upper = self.oracle.allocation_limit as usize == self.backing.len();
        let mut collection: Option<std::result::Result<(rekursiv_model::Model, bool), Status>> =
            None;
        for cycle in 0..limit {
            if self.rtl.cpu_halted_o != 0 || self.rtl.cpu_service_o != 0 {
                ensure!(
                    !launched && expected_object.is_none(),
                    "processor stopped with an outstanding object command"
                );
                return Ok(retired);
            }
            if self.rtl.cpu_gc_active_o != 0 {
                // This model is only a test comparison. No planned address,
                // root list, or collector decision is sent to the executor.
                self.tick()?;
                if self.rtl.cpu_gc_active_o == 0 {
                    ensure!(
                        self.rtl.cpu_fault_o == 0,
                        "machine collector failed: status {}",
                        self.rtl.cpu_last_status_o
                    );
                    let (oracle, minor) = collection
                        .take()
                        .expect("collector entry observed")
                        .map_err(|e| eyre::eyre!("RTL collected despite model error {e:?}"))?;
                    self.oracle = oracle;
                    // Only a full collection changes semispace.
                    if !minor {
                        from_upper = !from_upper;
                    }
                    self.compare_state()?;
                    self.compare_processor(model)?;
                }
                continue;
            }
            let barrier = image.code[model.pc as usize].is_none_or(|i| i.object_barrier());
            if candidate.is_none() {
                model.low_space = self.oracle.low_space();
                // A barrier executes in the cycle its launched reply arrives,
                // with the reply forwarded as Object (recovery excepted).
                let forwarded = (launched && barrier)
                    .then(|| {
                        response.or(expected_object
                            .as_ref()
                            .map(|o: &rekursiv_model::Outcome| o.response))
                    })
                    .flatten()
                    .filter(|r| r.status == Status::Ok);
                candidate = Some(match forwarded {
                    Some(r)
                        if image.code[model.pc as usize].is_some_and(|i| {
                            i.recovery == rekursiv_asm::processor::Recovery::None
                        }) =>
                    {
                        let mut joined = model.clone();
                        joined.object = r.data.bits();
                        joined.prepare(image, self.rtl.cpu_irq_i != 0)
                    }
                    _ => model.prepare(image, self.rtl.cpu_irq_i != 0),
                });
            }
            self.drive_memory();
            // Periodic command backpressure and independently delayed response consumption.
            self.rtl.cpu_command_enable_i = (cycle % 7 >= 3) as u8;
            self.rtl.cpu_response_enable_i = (wait >= self.timing.response_stall) as u8;
            self.rtl.eval();
            if self.rtl.rsp_valid_o != 0 {
                wait += 1;
            } else {
                wait = 0;
            }
            let ports = self.processor_ports();
            let mut new_launch = None;
            let mut new_launched_fetch: Option<Replayable> = None;
            if self.rtl.cpu_cmd_valid_o != 0
                && self.rtl.cpu_command_enable_i != 0
                && self.rtl.cmd_ready_o != 0
            {
                // A replay is a standalone Fetch of the missed reference, then
                // for a stream the bare stream read again; any other command
                // belongs to the current instruction, and a launched Fetch is
                // speculative.
                let expected_command = if let Some(r) = replay {
                    replaying = true;
                    let data = Word::from_bits(r.data)?;
                    Some(match r.stream {
                        Some(advance) if r.read => rekursiv_asm::Command {
                            memory: rekursiv_asm::Memory::Read,
                            prepared: true,
                            stream: true,
                            advance,
                            data,
                            ..Default::default()
                        },
                        stream => rekursiv_asm::Command {
                            pager: rekursiv_asm::Pager::Fetch,
                            stream: stream.is_some(),
                            data,
                            ..Default::default()
                        },
                    })
                } else {
                    let launches = image.code[model.pc as usize].is_some_and(|i| i.launches());
                    candidate
                        .as_ref()
                        .unwrap()
                        .as_ref()
                        .map_err(|e| eyre::eyre!("RTL issued command despite predicted fault {e}"))?
                        .1
                        .map(|mut c| {
                            c.speculative = launches && c.pager == rekursiv_asm::Pager::Fetch;
                            c
                        })
                };
                let expected_ports = expected_command.map(|c| c.encode()).transpose()?;
                ensure!(
                    Some(ports) == expected_ports,
                    "processor command differs from model: RTL {ports:?}, model {expected_ports:?}"
                );
                if let Some(previous) = expected_object.take() {
                    ensure!(
                        launched && barrier && self.rtl.rsp_valid_o != 0,
                        "processor reissued command"
                    );
                    retiring = Some((previous, accepted_ports.take().unwrap(), transaction_start));
                }
                transaction_start = (
                    self.transfers.len(),
                    self.store_requests.len(),
                    self.stats.responses,
                );
                expected_object = Some(self.oracle.execute_raw(ports, false));
                accepted_ports = Some(ports);
                if !replaying {
                    let launches = image.code[model.pc as usize].unwrap().launches();
                    new_launch = Some(launches);
                    new_launched_fetch = if !launches {
                        None
                    } else if ports.speculative != 0 {
                        Some(Replayable::Fetch(ports.data))
                    } else if ports.stream != 0 && ports.prepared != 0 {
                        Some(Replayable::Stream {
                            advance: ports.advance != 0,
                        })
                    } else {
                        None
                    };
                }
            }
            // Sample the reply inside tick, after external RAM has been driven.
            // A forwarded completion need not have been visible before tick.
            let barrier = barrier || candidate.as_ref().is_some_and(|c| c.is_err());
            let device_requests = self.device.requests.len();
            let device_completions = self.device.completions.len();
            let edges = self.tick()?;
            let received = edges.response;
            if received {
                response = edges.response_value;
            }
            // A barrier joins on the edge its reply is available.
            let joining = launched && response.is_some() && barrier;
            if self.device.requests.len() != device_requests {
                ensure!(
                    !launched && expected_object.is_none(),
                    "device request overtook an object command"
                );
                let i = image.code[model.pc as usize].expect("device instruction");
                ensure!(
                    i.device != rekursiv_asm::processor::Device::None,
                    "unsolicited device request"
                );
                let write = i.device == rekursiv_asm::processor::Device::Write;
                let expected = crate::device::Request {
                    address: model.rf[model.register_a(i)],
                    write,
                    data: if write { model.bus(i) as u32 } else { 0 },
                };
                ensure!(
                    self.device.requests.last() == Some(&expected),
                    "device request differs from instruction"
                );
            }
            if self.device.completions.len() != device_completions {
                ensure!(
                    device_response.is_none(),
                    "repeated device completion before retirement"
                );
                device_response = self.device.completions.last().map(|(_, reply)| *reply);
            }
            if received {
                let rsp = response.unwrap();
                if let Some((expected, ports, start)) = retiring.take() {
                    // OBJEKT already holds the next command's effects; the
                    // state comparison waits for that command's reply.
                    ensure!(
                        self.store_requests[start.1..] == expected.store,
                        "processor store transactions differ"
                    );
                    // The next request can already be in flight on the
                    // retiring edge. Check it with the next reply.
                    self.verify_reply(expected, rsp, start.0..transaction_start.0, start.2)?;
                    self.commands.push((ports, rsp));
                    transaction_start.2 += 1;
                } else {
                    let expected = expected_object
                        .take()
                        .ok_or_else(|| eyre::eyre!("unsolicited OBJEKT response"))?;
                    ensure!(
                        self.store_requests[transaction_start.1..] == expected.store,
                        "processor store transactions differ"
                    );
                    self.verify(expected, rsp, transaction_start.0, transaction_start.2)?;
                    self.commands.push((accepted_ports.take().unwrap(), rsp));
                    // The replay's last command publishes Object before its
                    // barrier, which is then prepared again with it. A stream
                    // read that misses again starts over with the Fetch.
                    if replaying {
                        replaying = false;
                        response = None;
                        let r = replay.as_mut().unwrap();
                        if rsp.status == Status::Ok && r.stream.is_some() && !r.read {
                            r.read = true;
                        } else if rsp.status == Status::Ok {
                            replay = None;
                            model.object = rsp.data.bits();
                            candidate = None;
                        } else if rsp.status == Status::Miss && r.read {
                            r.read = false;
                        }
                    }
                }
            }
            ensure!(
                retiring.is_none(),
                "launched reply did not arrive as the next command issued"
            );
            if joining
                && response.is_some_and(|r| r.status == Status::Miss)
                && launched_fetch.is_some()
            {
                // The launched command missed: LOGIK replays it next.
                let missed = response.take().unwrap();
                replay = launched_fetch.take().map(|l| match l {
                    Replayable::Fetch(data) => Replay {
                        data,
                        stream: None,
                        read: false,
                    },
                    Replayable::Stream { advance } => Replay {
                        data: missed.data.bits(),
                        stream: Some(advance),
                        read: false,
                    },
                });
                launched = false;
            } else if joining {
                let rsp = response.take().unwrap();
                ensure!(
                    rsp.status == Status::Ok,
                    "asynchronous OBJEKT fault {:?}",
                    rsp.status
                );
                model.object = rsp.data.bits();
                launched = false;
                launched_fetch = None;
                // A collector control joins on its own edge, then executes
                // with the joined Object: prepare it again.
                if self.rtl.cpu_retire_o == 0 && new_launch.is_none() {
                    candidate = None;
                }
            }
            // A command launched in the cycle an older reply was joined is
            // recorded after that join.
            if let Some(l) = new_launch {
                launched = l;
                launched_fetch = new_launched_fetch;
            }
            if self.rtl.cpu_gc_active_o != 0 {
                let mut expected = self.oracle.clone();
                let mut roots = vec![
                    Word::from_bits(model.estkr)?,
                    Word::from_bits(model.symbol)?,
                    Word::from_bits(model.object)?,
                    Word::from_bits(ports.data)?,
                ];
                roots.extend(
                    model.estk[..=model.sp as usize]
                        .iter()
                        .map(|&w| Word::from_bits(w).unwrap()),
                );
                roots.extend(model.roots.unwrap_or(image.roots));
                for i in image.code.iter().flatten() {
                    roots.push(i.data);
                    if let Some(c) = i.object {
                        roots.extend(c.expected_type);
                    }
                }
                // Fetch learns the required size from backing metadata; no
                // backing reads are performed by the collector itself.
                if ports.pager == 5 {
                    if let Some(record) = self
                        .store
                        .records
                        .get(&Word::from_bits(ports.data)?.identity()?)
                    {
                        roots.push(record.class);
                    }
                }
                // An explicit collection has no pending request.
                let explicit = image.code[model.pc as usize]
                    .is_some_and(|i| i.recovery == rekursiv_asm::processor::Recovery::Collect);
                let needed = if explicit {
                    0
                } else if ports.pager == 5 {
                    self.store
                        .records
                        .get(&Word::from_bits(ports.data)?.identity()?)
                        .map_or(0, |r| r.body.len() as u32)
                } else {
                    ports.alloc_size
                };
                // The collector microcode tries a minor collection first; the
                // datapath declines it when too few words remain.
                let minor = !explicit && expected.minor_possible(needed);
                collection = Some(
                    if minor {
                        expected.collect_minor(&roots, from_upper)
                    } else {
                        expected.collect_ram(&roots, from_upper, needed)
                    }
                    .map(|()| (expected, minor)),
                );
                response = None;
                self.stats.collections += 1;
                continue;
            }
            if self.rtl.cpu_fault_o != 0 {
                return Err(eyre::eyre!(
                    "processor fault {} at pc {}",
                    self.rtl.cpu_fault_o,
                    self.rtl.cpu_pc_o
                ));
            }
            if self.rtl.cpu_retire_o != 0 {
                let (mut next, _) = candidate
                    .take()
                    .unwrap()
                    .map_err(|e| eyre::eyre!("RTL retired instruction with model fault {e}"))?;
                if !launched {
                    if let Some(rsp) = response.take() {
                        let i = image.code[model.pc as usize].unwrap();
                        if rsp.status == Status::BoundsError && i.checks_bounds() {
                            next = model.clone();
                            model.bounds_branch(i).commit(&mut next, image);
                        } else {
                            ensure!(
                                rsp.status == Status::Ok,
                                "unexpected retirement on {:?}",
                                rsp.status
                            );
                            next.object = rsp.data.bits();
                        }
                    }
                }
                if let Some(reply) = device_response.take() {
                    ensure!(!reply.error, "processor retired a failed device operation");
                    next.device = reply.data;
                }
                *model = next;
                self.compare_processor(model)?;
                retired += 1;
                self.object_outstanding = launched;
                observe(self, model)?;
            } else {
                // Architectural state must remain stable during request and response stalls.
                self.compare_processor(model)?;
            }
        }
        Err(eyre::eyre!(
            "processor cycle limit exceeded at pc {}",
            self.rtl.cpu_pc_o
        ))
    }
}

/// A control-store program that allocates through collisions and reloads its first object.
pub fn assembly_image(source: &str) -> Result<(Image, u16)> {
    use rekursiv_model::processor::{CODE_WORDS, STACK_WORDS};
    let assembly = rekursiv_asm::text::assemble(
        source,
        0,
        &[
            ("CODE_WORDS", CODE_WORDS as i64),
            ("STACK_WORDS", STACK_WORDS as i64),
            ("NAM_WORDS", rekursiv_model::processor::NAM_WORDS as i64),
            ("PAGER_ENTRIES", crate::PAGER_ENTRIES as i64),
            (
                "ROOT_COUNT",
                (20 + STACK_WORDS + 2 * CODE_WORDS + 32) as i64,
            ),
        ],
    )?;
    let entry = assembly.entry.unwrap_or(0);
    let mut image = Image::from_assembly(&assembly)?;
    if image.collector_entry.is_none() {
        image = image.with_ram_collector(128)?;
    }
    Ok((image, entry))
}

pub fn allocation_image() -> Result<Image> {
    Ok(assembly_image(include_str!("../../../microcode/allocation.uc"))?.0)
}

pub fn allocation_example(h: &mut Harness<'_>) -> Result<String> {
    let image = allocation_image()?;
    h.load_processor(&image)?;
    h.start_processor(0)?;
    let mut model = Processor::default();
    // Collection examines embedded roots throughout the configured control
    // store, including unused words. Keep the example budget proportional to
    // that scan as the language interpreter grows the store.
    let limit = 100_000 * rekursiv_model::processor::CODE_WORDS.div_ceil(1024);
    let retired = h.run_processor(&image, &mut model, limit)?;
    ensure!(
        model.rf[0] == 0 && model.estkr == Word::signed(1234).bits() && h.stats.collections >= 1,
        "processor allocation example failed"
    );
    Ok(format!("{retired} RTL microinstructions; 21 allocations, collection under pager pressure, recovered field=1234"))
}

/// Repeated allocations force autonomous collections. The Rust loop only clocks
/// devices and checks results; the collector executes from the loaded image.
pub fn collection_example(h: &mut Harness<'_>) -> Result<String> {
    let (image, entry) = assembly_image(include_str!("../../../microcode/collection.uc"))?;
    h.load_processor(&image)?;
    h.start_processor(entry)?;
    let mut model = Processor::default();
    let limit = 200_000 * rekursiv_model::processor::CODE_WORDS.div_ceil(1024);
    h.run_processor(&image, &mut model, limit)?;
    ensure!(
        model.rf[8] == 0 && h.stats.collections == 5 && h.rtl.dbg_next_identity_o == 8,
        "autonomous collection result"
    );
    Ok("7 allocations, 5 machine collections and retries; no host recovery commands".into())
}

/// A launched command that can reply Miss: a speculative Fetch of a reference,
/// or a read through the stream.
#[derive(Clone, Copy, Debug)]
enum Replayable {
    Fetch(u64),
    Stream { advance: bool },
}

/// LOGIK's replay of a missed command: a Fetch of `data`, with the stream bit
/// for a stream read, which is then reissued (`read`).
#[derive(Clone, Copy, Debug)]
struct Replay {
    data: u64,
    stream: Option<bool>,
    read: bool,
}
