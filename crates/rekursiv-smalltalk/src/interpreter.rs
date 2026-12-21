//! Offline microcode assembly. This module does not interpret guest bytecodes.
use crate::{Error, Result};
use rekursiv_asm::{text, Word};

pub const SOURCE: &str = include_str!("../../../microcode/smalltalk/interpreter.uc");
pub const SENDS_SOURCE: &str = include_str!("../../../microcode/smalltalk/sends.uc");
pub const BLOCKS_SOURCE: &str = include_str!("../../../microcode/smalltalk/blocks.uc");
pub const MESSAGES_SOURCE: &str = include_str!("../../../microcode/smalltalk/messages.uc");
pub const PRIMITIVES_SOURCE: &str =
    include_str!("../../../microcode/smalltalk-common/primitives.uc");
pub const INTEGERS_SOURCE: &str = include_str!("../../../microcode/smalltalk/integers.uc");
pub const INDEXED_SOURCE: &str = include_str!("../../../microcode/smalltalk/indexed.uc");
pub const STORAGE_SOURCE: &str = include_str!("../../../microcode/smalltalk/storage.uc");
pub const PERFORM_SOURCE: &str = include_str!("../../../microcode/smalltalk/perform.uc");
pub const SCHEDULER_SOURCE: &str = include_str!("../../../microcode/smalltalk/scheduler.uc");
pub const EVENTS_SOURCE: &str = include_str!("../../../microcode/smalltalk/events.uc");
pub const CLOCKS_SOURCE: &str = include_str!("../../../microcode/smalltalk/clocks.uc");
pub const SYSTEM_SOURCE: &str = include_str!("../../../microcode/smalltalk/system.uc");
pub const LOWSPACE_SOURCE: &str = include_str!("../../../microcode/smalltalk/lowspace.uc");
pub const DISK_SOURCE: &str = include_str!("../../../microcode/smalltalk/disk.uc");
pub const BITMAPS_SOURCE: &str = include_str!("../../../microcode/smalltalk/bitmaps.uc");
pub const INPUT_SOURCE: &str = include_str!("../../../microcode/smalltalk/input.uc");
pub const STREAMS_SOURCE: &str = include_str!("../../../microcode/smalltalk/streams.uc");
pub const FLOATS_SOURCE: &str = include_str!("../../../microcode/smalltalk/floats.uc");
pub const IDENTITIES_SOURCE: &str = include_str!("../../../microcode/smalltalk/identities.uc");
pub const BITBLT_SOURCE: &str = include_str!("../../../microcode/smalltalk/bitblt.uc");
pub const COMMON_SOURCE: &str = concat!(
    include_str!("../../../microcode/smalltalk-common/variables.uc"),
    "\n",
    include_str!("../../../microcode/smalltalk-common/returns.uc"),
    "\n",
    include_str!("../../../microcode/smalltalk-common/activation.uc"),
    "\n",
    include_str!("../../../microcode/smalltalk-common/boundary.uc"),
    "\n",
    include_str!("../../../microcode/smalltalk-common/stack.uc"),
    "\n",
    include_str!("../../../microcode/smalltalk-common/branches.uc"),
    "\n",
    include_str!("../../../microcode/smalltalk-common/compare.uc"),
    "\n",
    include_str!("../../../microcode/smalltalk-common/arithmetic.uc"),
    "\n",
    include_str!("../../../microcode/smalltalk-common/dispatch.uc"),
    "\n",
);
pub const DISPATCH_SOURCE: &str = include_str!("../../../microcode/smalltalk/dispatch.uc");
pub const COLLECTOR_ENTRY: u16 = 8064;

/// Assemble a root activation whose context and object graph are already
/// converted. Loading must finish while the processor is halted. The context
/// is both an explicit boot root and, after start, a tagged value register.
pub fn assemble(active_context: Word) -> Result<text::Assembly> {
    assemble_with(active_context, Dispatch::Object)
}

#[derive(Clone, Copy, Debug)]
pub enum Dispatch<'a> {
    /// Run unobservable leaf activations on the hardware stacks.
    Leaf {
        words: usize,
        stress_gc: bool,
    },
    Object,
    /// Preload the bytecodes of one method, including operand bytes.
    Fixed {
        words: usize,
        first_ip: usize,
        bytes: &'a [u8],
    },
    Demand {
        words: usize,
    },
}

pub fn assemble_with(active_context: Word, dispatch: Dispatch<'_>) -> Result<text::Assembly> {
    if !active_context.is_reference() {
        return Err(Error("active context must be a stored object".into()));
    }
    let mut constants = vec![("ACTIVE_CONTEXT", active_context.bits() as i64)];
    let mut sends = std::borrow::Cow::Borrowed(SENDS_SOURCE);
    if let Dispatch::Leaf { words, stress_gc } = dispatch {
        if words < 512 {
            return Err(Error("leaf dispatch needs a spare NAM word".into()));
        }
        let (before, after) = SENDS_SOURCE
            .split_once("\nnormal_activate:\n")
            .ok_or_else(|| Error("missing activation point".into()))?;
        let mut leaf = include_str!("../../../microcode/smalltalk/leaf.uc").to_owned();
        if stress_gc {
            leaf = leaf.replace("\nleaf_return:\n", "\nleaf_return:\n    gc=Collect\n");
        }
        sends = std::borrow::Cow::Owned(format!("{before}\nnormal_activate:\n{leaf}\n{after}"));
    }
    let mut common = std::borrow::Cow::Borrowed(COMMON_SOURCE);
    if let Dispatch::Fixed { words, .. } | Dispatch::Demand { words } = dispatch {
        if !words.is_power_of_two() || !(512..=4096).contains(&words) {
            return Err(Error("method window requires 512 to 4096 NAM words".into()));
        }
        // Use a power of two window above the normal 256 dispatch entries.
        let mask = words / 2 - 1;
        let mut entries = vec![None; mask + 1];
        if let Dispatch::Fixed {
            first_ip, bytes, ..
        } = dispatch
        {
            if bytes.len() > entries.len() {
                return Err(Error("method exceeds NAM window".into()));
            }
            for (i, &byte) in bytes.iter().enumerate() {
                entries[(first_ip + i + 1) & mask] = Some(byte);
            }
        }
        constants.push(("WINDOW_MASK", mask as i64));
        constants.push((
            "DEMAND",
            i64::from(matches!(dispatch, Dispatch::Demand { .. })),
        ));
        let (before, fallback) = COMMON_SOURCE
            .split_once("\ndecoded:\n")
            .ok_or_else(|| Error("missing bytecode dispatch point".into()))?;
        let window = include_str!("../../../microcode/smalltalk/nam.uc");
        let mut source = format!("{before}\ndecoded:\n{window}\n{fallback}");
        for (n, byte) in entries.iter().enumerate() {
            // Invalid slots use a guard outside the byte range.
            source.push_str(&format!(
                "\n.nam {}, {}, {}",
                256 + n,
                byte.unwrap_or(0),
                byte.map_or(256, u16::from)
            ));
        }
        common = std::borrow::Cow::Owned(source);
    }
    let assembly = text::assemble(
        &format!(
            "{SOURCE}\n{common}\n{DISPATCH_SOURCE}\n{sends}\n{BLOCKS_SOURCE}\n{MESSAGES_SOURCE}\n{PRIMITIVES_SOURCE}\n{INTEGERS_SOURCE}\n{INDEXED_SOURCE}\n{STORAGE_SOURCE}\n{PERFORM_SOURCE}\n{SCHEDULER_SOURCE}\n{EVENTS_SOURCE}\n{CLOCKS_SOURCE}\n{SYSTEM_SOURCE}\n{LOWSPACE_SOURCE}\n{INPUT_SOURCE}\n{BITMAPS_SOURCE}\n{DISK_SOURCE}\n{STREAMS_SOURCE}\n{FLOATS_SOURCE}\n{IDENTITIES_SOURCE}\n{BITBLT_SOURCE}"
        ),
        0,
        &constants,
    )
    .map_err(|e| Error(format!("Smalltalk microcode: {e}")))?;
    if assembly.code.keys().any(|&pc| pc >= COLLECTOR_ENTRY) {
        return Err(Error("interpreter overlaps the machine collector".into()));
    }
    Ok(assembly)
}
