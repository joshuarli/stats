#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Family {
    Cpu,
    Load,
    Mem,
    Uptime,
    Disks,
    Nets,
    Psi,
    Filesystems,
    Block,
    Gpu,
    Power,
    Services,
}

const NAMES: [(&str, Family); 12] = [
    ("cpu", Family::Cpu),
    ("load", Family::Load),
    ("mem", Family::Mem),
    ("uptime", Family::Uptime),
    ("disks", Family::Disks),
    ("nets", Family::Nets),
    ("psi", Family::Psi),
    ("filesystems", Family::Filesystems),
    ("block", Family::Block),
    ("gpu", Family::Gpu),
    ("power", Family::Power),
    ("services", Family::Services),
];

const BASE: [Family; 4] = [Family::Cpu, Family::Load, Family::Mem, Family::Uptime];

/// The metric groups the agent reads. A group left out is absent from samples and is not marked unavailable.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Families(u16);

impl Default for Families {
    fn default() -> Self {
        NAMES.iter().fold(Self(0), |families, (_, family)| families.with(*family))
    }
}

impl Families {
    const fn with(self, family: Family) -> Self {
        Self(self.0 | (1 << family as u16))
    }

    pub const fn has(self, family: Family) -> bool {
        self.0 & (1 << family as u16) != 0
    }

    pub fn parse(names: &[String]) -> Result<Self, String> {
        let mut families = Self(0);
        for name in names {
            let Some((_, family)) = NAMES.iter().find(|(known, _)| known == name) else {
                return Err(format!("families does not know {name:?}"));
            };
            if families.has(*family) {
                return Err(format!("families lists {name} twice"));
            }
            families = families.with(*family);
        }
        if !BASE.iter().any(|family| families.has(*family)) {
            return Err("families must include at least one of cpu, load, mem, and uptime".to_owned());
        }
        Ok(families)
    }
}
