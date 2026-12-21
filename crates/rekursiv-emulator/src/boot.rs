//! Offline loading adapters. Only this module knows the Smalltalk image format.
use crate::Machine;
use eyre::{ensure, Result};
use rekursiv_asm::{text, Entry, Service, Status};
use rekursiv_model::{
    processor::{Image, CODE_WORDS, STACK_WORDS},
    store::Record,
};
use rekursiv_smalltalk::{interpreter, layout, source, target};
use std::collections::BTreeMap;
pub const DEFAULT_PAGER_ENTRIES: usize = 65_536;
pub const COLLECTOR_ENTRY: u16 = 8064;
pub const DEFAULT_DISPLAY_SIZE: (u32, u32) = (1024, 768);
pub struct Loaded {
    pub machine: Machine,
    pub symbols: BTreeMap<String, i64>,
}

pub fn microcode(source: &str, memory_words: usize) -> Result<Loaded> {
    microcode_with_pager(source, memory_words, DEFAULT_PAGER_ENTRIES)
}

pub fn microcode_with_pager(
    source: &str,
    memory_words: usize,
    pager_entries: usize,
) -> Result<Loaded> {
    validate_pager_entries(pager_entries)?;
    let assembly = text::assemble(
        source,
        0,
        &[
            ("CODE_WORDS", CODE_WORDS as i64),
            ("STACK_WORDS", STACK_WORDS as i64),
            ("NAM_WORDS", rekursiv_model::processor::NAM_WORDS as i64),
            ("PAGER_ENTRIES", pager_entries as i64),
            (
                "ROOT_COUNT",
                (20 + STACK_WORDS + 2 * CODE_WORDS + 32) as i64,
            ),
        ],
    )?;
    let mut image = Image::from_assembly(&assembly)?;
    if image.collector_entry.is_none() {
        image = image.with_ram_collector(COLLECTOR_ENTRY)?;
    }
    Ok(Loaded {
        machine: Machine::new(
            image,
            assembly.entry.unwrap_or(0),
            pager_entries,
            memory_words,
        )?,
        symbols: assembly.symbols,
    })
}

/// Convert and verify before starting execution, then seed external storage.
/// Subsequent object faults, allocation, and collection execute in the machine.
pub fn smalltalk(bytes: &[u8], memory_words: usize) -> Result<Loaded> {
    smalltalk_with_pager(bytes, memory_words, DEFAULT_PAGER_ENTRIES)
}

pub fn smalltalk_with_pager(
    bytes: &[u8],
    memory_words: usize,
    pager_entries: usize,
) -> Result<Loaded> {
    smalltalk_with_display(bytes, memory_words, pager_entries, DEFAULT_DISPLAY_SIZE)
}

/// As [`smalltalk_with_pager`], with the guest's display configured to
/// `display` pixels, for a device smaller than the default.
pub fn smalltalk_with_display(
    bytes: &[u8],
    memory_words: usize,
    pager_entries: usize,
    display: (u32, u32),
) -> Result<Loaded> {
    load_smalltalk(
        bytes,
        memory_words,
        pager_entries,
        Some(display),
        Profile::default(),
    )
}

/// Preserve the saved display and 16-entry RTL test configuration for trace comparisons.
pub fn smalltalk_saved_display(bytes: &[u8], memory_words: usize) -> Result<Loaded> {
    load_smalltalk(bytes, memory_words, 16, None, Profile::default())
}

pub fn validate_pager_entries(entries: usize) -> Result<()> {
    ensure!(
        entries.is_power_of_two() && (2..=65_536).contains(&entries),
        "pager entries must be a power of two between 2 and 65536"
    );
    Ok(())
}

#[derive(Clone, Copy, Debug, Default)]
pub enum Profile {
    #[default]
    Object,
    Leaf,
    Fixed(u16),
    Demand,
}

impl std::str::FromStr for Profile {
    type Err = eyre::Report;
    fn from_str(s: &str) -> Result<Self> {
        Ok(match s {
            "leaf" => Self::Leaf,
            "object" => Self::Object,
            "demand" => Self::Demand,
            _ => Self::Fixed(s.parse()?),
        })
    }
}

pub fn load_smalltalk(
    bytes: &[u8],
    memory_words: usize,
    pager_entries: usize,
    display: Option<(u32, u32)>,
    profile: Profile,
) -> Result<Loaded> {
    validate_pager_entries(pager_entries)?;
    ensure!(
        rekursiv_smalltalk::checksum(bytes) == rekursiv_smalltalk::IMAGE_SHA256,
        "Smalltalk loader requires the pinned Xerox V2 image"
    );
    let mut source = source::Image::parse(bytes)?;
    let context = source.initial_context()?;
    if let Some(display) = display {
        configure_saved_display(&mut source, context, display)?;
    }
    let converted = target::Image::convert(&source, &layout::BOOT_ROOTS)?;
    converted.verify_against(&source)?;
    let words = rekursiv_model::processor::NAM_WORDS;
    let dispatch = match profile {
        Profile::Leaf => interpreter::Dispatch::Leaf {
            words,
            stress_gc: false,
        },
        Profile::Object => interpreter::Dispatch::Object,
        Profile::Demand => interpreter::Dispatch::Demand { words },
        Profile::Fixed(oop) => {
            let Some(source::Body::Method { header, bytes, .. }) =
                source.objects.get(&oop).map(|o| &o.body)
            else {
                eyre::bail!("expected a CompiledMethod oop");
            };
            interpreter::Dispatch::Fixed {
                words,
                first_ip: header.initial_ip(),
                bytes,
            }
        }
    };
    let assembly = interpreter::assemble_with(layout::reference(context)?, dispatch)?;
    let mut program = Image::from_assembly(&assembly)?.with_ram_collector(COLLECTOR_ENTRY)?;
    program.roots[..26].copy_from_slice(&converted.roots[..26]);
    let mut machine = Machine::new(
        program,
        assembly.entry.unwrap_or(0),
        pager_entries,
        memory_words,
    )?;
    for r in &converted.records {
        machine.objekt.store.records.insert(
            r.reference.identity()?,
            Record {
                reference: r.reference,
                class: r.class,
                cond: r.cond,
                body: r.body.clone(),
            },
        );
    }
    let root = converted
        .records
        .iter()
        .find(|r| r.source_oop == context)
        .unwrap();
    ensure!(
        root.body.len() <= memory_words / 2,
        "saved context exceeds the active semispace"
    );
    machine.objekt.memory[..root.body.len()].copy_from_slice(&root.body);
    let entry = Entry {
        reference: root.reference,
        class: root.class,
        size: root.body.len() as u32,
        base: 0,
        representation: root.body[0],
        new: false,
        modified: false,
        cond: root.cond,
    };
    for service in [
        Service::Install(entry),
        Service::ReserveIdentities(allocation_start(
            converted.next_identity,
            pager_entries,
            machine.objekt.store.records.keys().copied(),
        )),
        Service::CompactClass {
            code: 2,
            class: layout::reference(12)?,
        },
    ] {
        let status = machine.objekt.service(service, false).response.status;
        ensure!(status == Status::Ok, "boot service failed: {status:?}");
    }
    machine.enable_guest_counter(assembly.symbols["decoded"] as u16)?;
    Ok(Loaded {
        machine,
        symbols: assembly.symbols,
    })
}

/// Offline configuration of the pinned snapshot, before any microcode runs.
/// SystemDictionary>>snapshotAs:thenQuit: saved a 640x100 Display to save disk
/// space, with its original height (480) in temporary 2. On resumption it sends
/// DisplayScreen displayHeight: height, which takes the width from Display.
/// Set those two inputs; the guest still allocates/registers its full display
/// and restores the desktop through its own displayExtent: implementation.
fn configure_saved_display(
    source: &mut source::Image,
    context: u16,
    (width, height): (u32, u32),
) -> Result<()> {
    let saved = source.objects.get_mut(&context).unwrap();
    ensure!(
        saved.pointer(layout::context::METHOD_OR_ARGUMENT_COUNT)? == 0x6b64
            && saved.pointer(layout::context::INSTRUCTION_POINTER)? == layout::integer_oop(144)?
            && saved.pointer(layout::context::TEMPORARY_START + 2)? == layout::integer_oop(480)?,
        "unexpected saved display restoration context"
    );
    let source::Body::Pointers(fields) = &mut saved.body else {
        unreachable!()
    };
    fields[layout::context::TEMPORARY_START + 2] = layout::integer_oop(height as i32)?;

    // Oop 0x033c is the Display association in this checksum-pinned image.
    let display = source.objects[&0x033c].pointer(1)?;
    let form = source.objects.get_mut(&display).unwrap();
    ensure!(
        form.pointer(1)? == layout::integer_oop(640)?
            && form.pointer(2)? == layout::integer_oop(100)?,
        "unexpected saved Display extent"
    );
    let bits = form.pointer(0)?;
    let source::Body::Pointers(fields) = &mut form.body else {
        unreachable!()
    };
    fields[1] = layout::integer_oop(width as i32)?;
    // Keep the short saved Form valid until the guest replaces it. Preserve
    // its pixels row by row rather than reinterpreting the old row stride.
    let source::Body::Words(words) = &mut source.objects.get_mut(&bits).unwrap().body else {
        eyre::bail!("saved Display bitmap is not a word object")
    };
    ensure!(
        words.len() == 40 * 100,
        "unexpected saved Display bitmap size"
    );
    let stride = width as usize / 16;
    let mut resized = vec![0; stride * 100];
    for (old, new) in words
        .as_chunks::<40>()
        .0
        .iter()
        .zip(resized.chunks_exact_mut(stride))
    {
        new[..40].copy_from_slice(old);
    }
    *words = resized;
    Ok(())
}

/// Prefer the longest unused run in the next pager revolution. Count every
/// imported object, including those still on disk. A full table keeps the
/// original cursor and delegates replacement to OBJEKT as usual.
fn allocation_start(minimum: u64, entries: usize, imported: impl Iterator<Item = u64>) -> u64 {
    let mask = entries - 1;
    let mut used = vec![false; entries];
    for id in imported {
        used[id.wrapping_sub(minimum) as usize & mask] = true;
    }
    let (mut best, mut length, mut run) = (0, 0, 0);
    for (index, taken) in used.into_iter().enumerate() {
        run = if taken { 0 } else { run + 1 };
        if run > length {
            best = index + 1 - run;
            length = run;
        }
    }
    minimum + best as u64
}

#[test]
fn cursor_avoids_imported_slots_without_changing_guest_codes() {
    let start = |n, ids: &[u64]| allocation_start(target::NEXT_IDENTITY, n, ids.iter().copied());
    assert_eq!(start(2, &[1, 2]), 32768);
    assert_eq!(start(16, &[1, 2, 16, 31]), 32771);
    assert_eq!(start(8, &[2, 5]), 32768);
    assert_eq!(start(32768, &[1, 19367]), 32770);
    assert_eq!(start(65536, &[1, 19367]), 32768);
    assert!(target::source_oop(rekursiv_asm::Word::reference(32768, true).unwrap()).is_err());
}
