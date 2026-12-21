//! Prepare scalar or general writes before retiring an instruction.
use super::{scalar::ScalarWrites, Machine};
use rekursiv_asm::{processor::Instruction, Command};
use rekursiv_model::processor::{Image, Processor};

pub(super) enum Writes {
    Scalar(ScalarWrites),
    General(rekursiv_model::processor::PendingWrites),
}
impl Writes {
    pub(super) fn object(&mut self, value: u64) {
        match self {
            Self::Scalar(w) => w.object = value,
            Self::General(w) => w.object = value,
        }
    }
    pub(super) fn device(&mut self, value: u32) {
        let Self::General(w) = self else {
            unreachable!("device words use general preparation")
        };
        w.device = value;
    }
    #[inline(always)]
    pub(super) fn commit(self, cpu: &mut Processor, image: &Image, i: Instruction) {
        match self {
            Self::Scalar(w) => w.commit(cpu, image, i),
            Self::General(w) => w.commit(cpu, image),
        }
    }
}

pub(super) fn prepare(m: &mut Machine, irq: bool, out: &mut Writes) -> Result<Option<Command>, u8> {
    let (writes, command) = if m.recovering() {
        if let Some(decoded) = m
            .recovery_code
            .get(m.cpu.pc as usize)
            .and_then(Option::as_ref)
        {
            decoded
                .prepare(&m.cpu, irq)
                .map(|(w, c)| (Writes::Scalar(w), c))
        } else {
            m.cpu
                .prepare_recovery_writes(&m.image, irq)
                .map(|(w, c)| (Writes::General(w), c))
        }
    } else if let Some(decoded) = m
        .scalar_code
        .get(m.cpu.pc as usize)
        .and_then(Option::as_ref)
    {
        decoded
            .prepare(&m.cpu, irq)
            .map(|(w, c)| (Writes::Scalar(w), c))
    } else {
        m.cpu
            .prepare_writes(&m.image, irq)
            .map(|(w, c)| (Writes::General(w), c))
    }?;
    *out = writes;
    Ok(command)
}
impl Default for Writes {
    fn default() -> Self {
        Self::Scalar(ScalarWrites::default())
    }
}
