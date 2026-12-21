//! Run identical microcode on the interpreter and on RTL in lockstep with the model.
use eyre::Result;
use rekursiv_model::processor::{Processor, NAM_WORDS, STACK_WORDS};
use rekursiv_sim::{processor::assembly_image, runtime, Harness, Timing};

fn compare(source: &str) -> Result<Processor> {
    let (image, entry) = assembly_image(source)?;
    let rt = runtime()?;
    let mut h = Harness::new(
        &rt,
        Timing {
            request_delay: 3,
            memory_latency: 5,
            ..Timing::default()
        },
        None,
    )?;
    h.load_processor(&image)?;
    h.start_processor(entry)?;
    let mut oracle = Processor {
        pc: entry,
        ..Default::default()
    };
    h.run_processor(&image, &mut oracle, 1_000_000)?;
    let mut m = rekursiv_emulator::Machine::new(image, entry, 16, 512)?;
    m.run_steps(1_000_000)?;
    assert!(m.cpu.halted);
    assert_eq!(m.cpu, oracle);
    Ok(oracle)
}

#[test]
fn substitute_both_registers_and_the_literal() -> Result<()> {
    let cpu = compare(include_str!("../../../microcode/substitution.uc"))?;
    assert_eq!(&cpu.rf[..3], &[40, 13, 11]);
    assert_eq!(&cpu.rf[3..5], &[11, 13]);
    assert_eq!(cpu.rf[7], 0);
    assert_eq!(cpu.rf[15], 13);
    Ok(())
}

#[test]
fn only_taken_dispatch_releases_the_buffer() -> Result<()> {
    let cpu = compare(include_str!("../../../microcode/ahead.uc"))?;
    assert_eq!(&cpu.rf[..3], &[41, 97, 41]);
    Ok(())
}

#[test]
fn load_and_run_two_abstract_instructions() -> Result<()> {
    let cpu = compare(include_str!("../../../microcode/load-nam.uc"))?;
    assert_eq!(&cpu.rf[..2], &[3, 10]);
    Ok(())
}

#[test]
fn runtime_load_rejects_fetch_and_overflow() -> Result<()> {
    for collision in ["Nam", "Map", "Both"] {
        let src = format!(".entry start\nstart: wrnam, apc=Increment, fetch={collision}\nhalt");
        assert!(assembly_image(&src).is_err());
    }
    let (image, entry) = assembly_image(
        ".entry start\nstart: d=NAM_WORDS, apc=Bus\nd=3, wrnam, apc=Increment\nhalt",
    )?;
    let mut m = rekursiv_emulator::Machine::new(image, entry, 16, 512)?;
    assert!(m.run_steps(8).is_err());
    assert_eq!(m.fault.unwrap().code, 5);
    assert_eq!(m.cpu.apc, NAM_WORDS as u32);
    assert!(m.cpu.nam_writes.is_none());
    Ok(())
}

#[test]
fn repair_a_bad_index_without_committing_the_store() -> Result<()> {
    let cpu = compare(include_str!("../../../microcode/bad-index.uc"))?;
    assert_eq!(&cpu.rf[3..=4], &[42, 42]);
    Ok(())
}

#[test]
fn repeated_fetch_and_simultaneous_dispatch() -> Result<()> {
    let cpu = compare(
        ".entry start
         .map 2, handler
         .nam 0, 1, 41
         .nam 1, 2, 42
         .nam 2, 2, 43
         .nam 3, 2, 44
         .nam 4, 2, 45
         start: fetch=Nam, apc=Increment
         fetch=Nam, ahead, apc=Increment
         fetch=Both, ahead, apc=Increment
         d=Namarg, r=Bus, rb=0, ldrb, fetch=Nam, ahead, apc=Increment, seq=Dispatch
         handler: d=Namarg, r=Bus, rb=1, ldrb
         fetch=Nam
         d=Namarg, r=Bus, rb=2, ldrb
         halt",
    )?;
    assert_eq!(&cpu.rf[..3], &[41, 43, 45]);
    assert_eq!(cpu.buffered_operand, None);
    Ok(())
}

#[test]
fn reject_undocumented_selector_combinations() {
    for fields in [
        "subra, subrb, subbrch",
        "subrb, subbrch",
        "subra=Dst, subrb",
        "subra, subrb=Src",
    ] {
        let src = format!(".entry start\nstart: {fields}\nhalt");
        assert!(assembly_image(&src).is_err(), "{fields}");
    }
}

#[test]
fn last_resident_words_survive_collection_and_runtime_load() -> Result<()> {
    let cpu = compare(
        "
.entry start
.nam NAM_WORDS-1, 7, 123
.map 7, next
start:
    d=STACK_WORDS-1, sp=Bus, esp=Sp, csp=Bus
    d=0xabcdef, cstk=Bus
    d=0xa000000064, page=Allocate, size=1, scan=0
    d=Object, estk=Bus
    d=0, esp=Bus, csp=Bus
    d=0, estk=Bus, cstk=Bus
    d=0xa000000064, page=Allocate, size=1, scan=0
    gc=Collect
    d=STACK_WORDS-1, esp=Bus, csp=Bus
    estk=Read, cstk=Read
    d=Estk, page=Fetch
    d=NAM_WORDS-1, apc=Bus
    fetch=Nam
    fetch=Map
    seq=Dispatch
next:
    d=Namarg, r=Bus, rb=3, ldrb
    d=0x1c0000011, wrnam, apc=Increment
    d=NAM_WORDS-1, apc=Bus
    fetch=Nam
    d=Namarg, r=Bus, rb=4, ldrb
    halt",
    )?;
    assert_eq!(cpu.sp as usize, STACK_WORDS - 1);
    assert_eq!(cpu.cstkr, 0xabcdef);
    assert_eq!(cpu.estkr, cpu.estk[STACK_WORDS - 1]);
    assert_eq!(&cpu.rf[3..=4], &[123, 17]);
    Ok(())
}
