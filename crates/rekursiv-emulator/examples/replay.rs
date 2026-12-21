//! Deterministic workstation replay. See docs/performance.md.
use eyre::{ensure, Result};
use rekursiv_asm::processor::Seq;
use rekursiv_emulator::{boot, presentation, timing, Machine, Statistics, Step};
use rekursiv_smalltalk::{checksum, IMAGE_SHA256};
use std::{env, fs, path::PathBuf, time::Instant};

const LIMIT: usize = 1_200_000;
const TRACE: &str = "b6b42ecdc4e52381e85ef30fde9669656ae1e665604819dd3ab04a4f06c8cd72";

fn cycles(m: &Machine) -> u64 {
    m.cycle_estimate().unwrap().cycles().total()
}

#[derive(Default)]
struct Phase {
    stats: Statistics,
    cycles: u64,
    sends: u64,
    count: usize,
}

impl Phase {
    fn finish(&mut self, name: &str, m: &Machine, sends: u64, n: usize) {
        let a = self.stats;
        let b = m.stats;
        let words = (n - self.count) as f64;
        println!("{name} end={n} retired/bc={:.3} estimated_cycles/bc={:.3} sends={} reads={} writes={} collisions={} saved_words={} gc_instructions={}",
            (b.retired-a.retired) as f64/words, (cycles(m)-self.cycles) as f64/words,
            sends-self.sends, b.objekt.field_reads-a.objekt.field_reads, b.objekt.field_writes-a.objekt.field_writes,
            b.objekt.fetch.collision_misses-a.objekt.fetch.collision_misses,
            b.objekt.store_writes-a.objekt.store_writes, b.collector_retired-a.collector_retired);
        *self = Self {
            stats: b,
            cycles: cycles(m),
            sends,
            count: n,
        };
    }
}

fn main() -> Result<()> {
    let args: Vec<_> = env::args().skip(1).collect();
    ensure!(
        (2..=3).contains(&args.len()) && matches!(args[0].as_str(), "idle" | "interactive"),
        "usage: replay interactive|idle OUTPUT_DIR [REFERENCE_DIR]"
    );
    let interactive = args[0] == "interactive";
    let out = PathBuf::from(&args[1]);
    fs::create_dir_all(&out)?;
    let reference = args.get(2).map(fs::canonicalize).transpose()?;
    if let Some(dir) = &reference {
        ensure!(
            *dir != out.canonicalize()?,
            "use a separate reference directory"
        );
    }
    let root = PathBuf::from(env::var("REKURSIV_ST80_DIR")?);
    let xerox = fs::read_to_string(root.join("trace2"))?;
    ensure!(checksum(xerox.as_bytes()) == TRACE);
    let expected: Vec<u8> = xerox
        .lines()
        .filter_map(|l| {
            l.strip_prefix("Bytecode <")?
                .split_once('>')?
                .0
                .parse()
                .ok()
        })
        .collect();
    ensure!(expected.len() == 499);
    let profile = env::var("REKURSIV_PROFILE")
        .unwrap_or_else(|_| "object".into())
        .parse()?;
    let mut loaded = boot::load_smalltalk(
        &fs::read(root.join("VirtualImage"))?,
        8_388_608,
        32_768,
        Some((640, 480)),
        profile,
    )?;
    println!(
        "profile={profile:?} nam={} stack={}",
        rekursiv_model::processor::NAM_WORDS,
        rekursiv_model::processor::STACK_WORDS
    );
    let m = &mut loaded.machine;
    let pc = |label: &str| loaded.symbols[label] as usize;
    let timeline = env::var_os("REPLAY_CLOCK").map(fs::read).transpose()?;
    let mut times = Vec::with_capacity(4 * LIMIT);
    if let Some(t) = &timeline {
        ensure!(t.len() == 4 * LIMIT, "bad timeline length");
    }
    let clock = if timeline.is_some() {
        "recorded"
    } else {
        "1000ticks/ms"
    };
    m.devices = presentation::workstation(0, if timeline.is_some() { u64::MAX } else { 1000 });
    if env::var_os("REPLAY_MEMORY").is_some() {
        m.memory_trace = Some(Vec::new());
    }
    m.objekt_metrics_enabled = true;
    use timing::MemoryProfile::*;
    let memory = match env::var("REKURSIV_MEMORY_PROFILE")
        .as_deref()
        .unwrap_or("1")
    {
        "0" => Baseline,
        "1" => Early,
        "2" => Forward,
        "3" => Words,
        "4" => Pages,
        "5" => Join,
        "6" => EarlyForward,
        _ => eyre::bail!("expected memory profile 0 through 6"),
    };
    m.enable_memory_estimate(timing::Config::DRAM, memory)?;
    let rev = std::process::Command::new("git")
        .args(["describe", "--always", "--dirty"])
        .output()?;
    println!("{} revision={} image={IMAGE_SHA256} screen=640x480 memory=8388608 pager=32768 first_id={} clock={clock} control_words={}",
        args[0],String::from_utf8_lossy(&rev.stdout).trim(),m.objekt.next_identity,
        m.image().code[..boot::COLLECTOR_ENTRY as usize].iter().flatten().count());
    let mut hits = vec![0u64; m.image().code.len()];
    let dispatch: Vec<_> = m
        .image()
        .code
        .iter()
        .map(|i| i.is_some_and(|i| i.seq == Seq::Dispatch))
        .collect();
    let mut trace = Vec::with_capacity(LIMIT * 13);
    let mut frames = Vec::new();
    let mut phase = Phase::default();
    let mut n = 0;
    let mut pending = None;
    let mut responses = 0;
    let started = Instant::now();
    let decoded = pc("decoded");
    let success = pc("bb_success");
    let sends = pc("send_prepare");
    let mut injected = None;
    while n < LIMIT {
        let at = m.cpu.pc as usize;
        let guest = !m.recovering();
        if guest && at == decoded && injected != Some(n) {
            injected = Some(n);
            let device = m.devices.clocks.as_mut().unwrap();
            if let Some(t) = &timeline {
                let ms = u32::from_le_bytes(t[4 * n..4 * n + 4].try_into()?) as u64;
                device.set_time(ms / 1000, (ms % 1000) as u16, ms);
            }
            times.extend((device.monotonic_ms as u32).to_le_bytes());
            if interactive {
                if n == 300_000 {
                    presentation::pointer(&mut m.devices, 300, 100);
                }
                let typing = (340_000..=790_000).contains(&n) && (n - 340_000) % 50_000 == 0;
                if typing || matches!(n, 870_000 | 1_060_000) {
                    if typing {
                        for down in [true, false] {
                            ensure!(presentation::key(&mut m.devices, 97, down)?);
                        }
                    } else {
                        ensure!(presentation::key(&mut m.devices, 129, n == 870_000)?);
                    }
                    ensure!(pending.is_none(), "no display change after prior input");
                    pending = Some((
                        n,
                        cycles(m),
                        m.devices
                            .display_bitmap
                            .as_ref()
                            .unwrap()
                            .visible
                            .clone()
                            .unwrap(),
                    ));
                }
            }
        }
        let step = m.step()?;
        ensure!(
            !matches!(step, Step::Halted | Step::Service(_)) && m.stats.retired < 300_000_000,
            "unexpected stop at {at} after {n}"
        );
        if !guest || step != Step::Retired {
            continue;
        }
        hits[at] += 1;
        if at == success {
            if let Some((when, start, before)) = &pending {
                if m.devices.display_bitmap.as_ref().unwrap().visible.as_ref() != Some(before) {
                    println!(
                        "input={when} first_changed_blit={n} estimated_response_cycles={}",
                        cycles(m) - start
                    );
                    pending = None;
                    responses += 1;
                }
            }
        }
        if !dispatch[at] {
            continue;
        }
        let opcode = m.cpu.rf[0] as u8;
        let mapped = if matches!(profile, boot::Profile::Leaf) && m.cpu.opcode == 256 {
            ensure!((120..=123).contains(&opcode));
            256
        } else {
            opcode as usize
        };
        ensure!(
            m.cpu.opcode == mapped && Some(m.cpu.ucar) == m.image().map[mapped],
            "mapping at {n} pc={at} opcode={opcode} stored={} ucar={} expected={:?} r13={} arg={}",
            m.cpu.opcode,
            m.cpu.ucar,
            m.image().map[mapped],
            m.cpu.rf[13],
            m.cpu.namarg
        );
        if n < expected.len() {
            ensure!(expected[n] == opcode, "Xerox divergence at {n}");
        }
        trace.extend(m.objekt.state.vr[1].bits().to_le_bytes());
        trace.extend((m.cpu.rf[8] - 1).to_le_bytes());
        trace.push(opcode);
        n += 1;
        let phase_name = match n {
            300_000 => "startup",
            340_000 if interactive => "pointer",
            870_000 if interactive => "typing",
            1_060_000 if interactive => "menu",
            LIMIT if interactive => "release",
            LIMIT => "idle",
            _ => continue,
        };
        phase.finish(phase_name, m, hits[sends], n);
        let frame = m
            .devices
            .display_bitmap
            .as_ref()
            .unwrap()
            .visible
            .as_ref()
            .unwrap();
        ensure!((frame.width, frame.height) == (640, 480));
        frames.extend(frame.words.iter().flat_map(|w| w.to_le_bytes()));
    }
    ensure!(
        m.stats.guest_bytecodes == n as u64 && times.len() == n * 4,
        "retired dispatch count disagrees with decode samples"
    );
    let input = m.devices.input.as_ref().unwrap();
    println!("host={:.3}s retired={} collector={} dispatches={n} bitblts={} keys={} motion={} responses={} device_requests={}",started.elapsed().as_secs_f64(),m.stats.retired,m.stats.collector_retired,hits[success],hits[pc("input_key_append")],hits[pc("input_motion_x")],responses,m.stats.device_requests);
    println!(
        "memory={memory:?} hits={}",
        m.cycle_estimate().unwrap().work().memory_hits
    );
    println!("{}", m.stats.objekt.report(&m.objekt));
    println!("{}", m.cycle_estimate().unwrap().report(&m.stats, 25.2)?);
    ensure!(input.is_empty() && input.overruns == 0);
    if interactive {
        ensure!(
            hits[pc("input_key_append")] == 22 && hits[pc("input_motion_x")] > 0 && responses == 12
        );
    }
    if let Some(requests) = &m.memory_trace {
        use std::io::Write;
        let mut file = std::io::BufWriter::new(fs::File::create(out.join("memory"))?);
        for &(addr, write) in requests {
            file.write_all(&(addr | (u32::from(write) << 31)).to_be_bytes())?;
        }
        file.flush()?;
    }
    fs::write(out.join("clock"), times)?;
    // Save all observations, even when one comparison fails. A timestamp
    // change can alter guest control flow while leaving pixels identical.
    let mut differences = Vec::new();
    for (file, data, size) in [("dispatch", &trace, 13), ("pixels", &frames, 640 * 480 / 8)] {
        println!("{file} sha256={}", checksum(data));
        fs::write(out.join(file), data)?;
        if let Some(dir) = &reference {
            let old = fs::read(dir.join(file))?;
            if old == *data {
                continue;
            }
            let index = old
                .chunks(size)
                .zip(data.chunks(size))
                .position(|(a, b)| a != b)
                .unwrap_or(old.len().min(data.len()) / size);
            let mut detail = format!("first {file} divergence at zero-based record {index}");
            if file == "dispatch" {
                for (name, records) in [("reference", &old), ("actual", data)] {
                    if let Some(record) = records.chunks_exact(size).nth(index) {
                        let method = u64::from_le_bytes(record[..8].try_into()?);
                        let ip = u32::from_le_bytes(record[8..12].try_into()?);
                        detail.push_str(&format!(" {name}=({method:#x},{ip},{})", record[12]));
                    }
                }
            }
            differences.push(detail);
        }
    }
    let mut counts = String::new();
    for (label, &addr) in &loaded.symbols {
        if let Some(&count) = hits.get(addr as usize) {
            if count != 0 {
                counts.push_str(&format!("{label} {addr} {count}\n"));
            }
        }
    }
    fs::write(out.join("hits"), counts)?;
    ensure!(differences.is_empty(), "{}", differences.join("\n"));
    Ok(())
}
