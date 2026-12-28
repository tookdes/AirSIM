use super::*;
use airsim_protocol::SimSlot;
use serde::{Deserialize, Serialize};
use std::fs::{self, File, OpenOptions};
use std::io::{self, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;
use std::time::{SystemTime, UNIX_EPOCH};

#[derive(Clone, Serialize, Deserialize)]
pub(super) struct StoredPairing {
    pub agent_id: String,
    pub device_name: Option<String>,
    pub host: String,
    pub control_port: u16,
    pub pcm_port: u16,
    pub secret: String,
    pub clock_offset: f64,
    pub phone_number: Option<String>,
}

#[derive(Clone, Default, Serialize, Deserialize)]
pub(super) struct StoreData {
    pub pairing: Option<StoredPairing>,
    #[serde(default)]
    pub pairing_client_id: Option<String>,
    pub sms: Vec<SmsMessage>,
    pub recents: Vec<CallRecord>,
    pub deleted_sms: Vec<String>,
    #[serde(default)]
    pub identities_scoped: bool,
    #[serde(skip)]
    pub read_only: bool,
}

impl StoreData {
    pub fn load(dir: &Path) -> io::Result<Self> {
        let path = dir.join("store.json");
        let mut data: Self = match fs::read(&path) {
            Ok(bytes) => serde_json::from_slice(&bytes)?,
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(Self::default()),
            Err(e) => return Err(e),
        };
        if let Some(pair) = data.pairing.as_ref().filter(|_| !data.identities_scoped) {
            for m in &mut data.sms {
                if m.source_agent_id.is_none() {
                    m.source_agent_id = Some(pair.agent_id.clone());
                }
            }
            for r in &mut data.recents {
                if r.source_agent_id.is_none() {
                    r.source_agent_id = Some(pair.agent_id.clone());
                }
            }
            for key in &mut data.deleted_sms {
                if let Some(id) = key.strip_prefix("delivery:") {
                    *key = format!("delivery:{}:{}:{id}", pair.agent_id.len(), pair.agent_id);
                } else {
                    let mut parts = key.splitn(3, '\0');
                    if let (Some(sender), Some(time), Some(rest)) =
                        (parts.next(), parts.next(), parts.next())
                    {
                        *key = format!(
                            "{}\0{sender}\0{}\0{rest}",
                            pair.agent_id,
                            normalize_time(time)
                        );
                    }
                }
            }
        }
        data.identities_scoped = true;
        for m in &mut data.sms {
            m.timestamp = normalize_time(&m.timestamp);
        }
        data.sms.sort_by(|a, b| b.timestamp.cmp(&a.timestamp));
        for r in &mut data.recents {
            r.started_at = r.started_at.as_deref().map(normalize_time);
        }
        Ok(data)
    }

    pub fn save(&self, dir: &Path) -> io::Result<()> {
        if self.read_only {
            return Err(io::ErrorKind::InvalidData.into());
        }
        fs::create_dir_all(dir)?;
        let tmp = dir.join(format!(".store-{}.tmp", Uuid::new_v4()));
        let mut file = OpenOptions::new()
            .create_new(true)
            .write(true)
            .mode(0o600)
            .open(&tmp)?;
        let result = (|| {
            file.write_all(&serde_json::to_vec(self)?)?;
            file.sync_all()?;
            fs::rename(&tmp, dir.join("store.json"))?;
            File::open(dir)?.sync_all()
        })();
        if result.is_err() {
            let _ = fs::remove_file(tmp);
        }
        result
    }

    pub fn upsert(&mut self, mut record: CallRecord) {
        if record.id.is_empty() {
            return;
        }
        record.source_agent_id = self.pairing.as_ref().map(|p| p.agent_id.clone());
        record.started_at = record.started_at.as_deref().map(normalize_time);
        self.recents
            .retain(|r| r.id != record.id || r.source_agent_id != record.source_agent_id);
        self.recents.push(record);
        self.recents.sort_by(|a, b| b.started_at.cmp(&a.started_at));
        self.recents.truncate(80);
    }

    // Only acknowledge IDs that survive the retention limit, or were deliberately deleted.
    pub fn merge_sms(&mut self, messages: Vec<SmsMessage>) -> Vec<String> {
        let mut candidates = Vec::new();
        self.identities_scoped = true;
        for mut m in messages {
            if m.content.is_empty() {
                continue;
            }
            m.source_agent_id = self.pairing.as_ref().map(|p| p.agent_id.clone());
            m.timestamp = normalize_time(&m.timestamp);
            let key = m.identity();
            if let Some(id) = m.delivery_id.clone().filter(|v| !v.is_empty()) {
                if !candidates.iter().any(|(k, _)| k == &key) {
                    candidates.push((key.clone(), id));
                }
            }
            if self.deleted_sms.contains(&key) {
                continue;
            }
            if let Some(old) = self.sms.iter_mut().find(|old| old.identity() == key) {
                fill_sms_line(&mut m, old);
                if m.sender.is_empty() {
                    m.sender = old.sender.clone();
                }
                *old = m;
            } else {
                self.sms.push(m);
            }
        }
        self.sms.sort_by(|a, b| b.timestamp.cmp(&a.timestamp));
        self.sms.truncate(400);
        candidates
            .into_iter()
            .filter_map(|(key, id)| {
                (self.deleted_sms.contains(&key) || self.sms.iter().any(|m| m.identity() == key))
                    .then_some(id)
            })
            .collect()
    }

    pub fn demo() -> Self {
        let mut data = Self {
            pairing: Some(StoredPairing {
                agent_id: "mock-agent".into(),
                device_name: Some("演示安卓".into()),
                host: "192.168.1.8".into(),
                control_port: 18080,
                pcm_port: 18081,
                secret: String::new(),
                clock_offset: 0.0,
                phone_number: None,
            }),
            ..Self::default()
        };
        for (i, direction) in ["incoming", "outgoing"].into_iter().enumerate() {
            data.sms.insert(
                0,
                SmsMessage {
                    sender: "10086".into(),
                    content: "演示消息".into(),
                    timestamp: format!("2026-01-02T08:1{i}:00Z"),
                    delivery_id: Some(format!("mock-{i}")),
                    direction: Some(direction.into()),
                    sim_slot: Some("SIM 1".into()),
                    sim_sub_id: None,
                    sim_number: None,
                    sim_carrier: None,
                    source_agent_id: Some("mock-agent".into()),
                },
            );
        }
        data.upsert(calls::record(
            "mock-history".into(),
            "outgoing",
            "ended",
            "10086",
            None,
        ));
        data
    }
}

fn normalize_time(value: &str) -> String {
    // Migrate the previous client's decimal Unix timestamps to the gateway's UTC format.
    if let Ok(seconds) = value.parse::<f64>() {
        if seconds.is_finite() && (0.0..=libc::time_t::MAX as f64).contains(&seconds) {
            let epoch = seconds as libc::time_t;
            let mut tm = std::mem::MaybeUninit::<libc::tm>::uninit();
            // SAFETY: gmtime_r initializes our own tm on success; no shared buffer.
            if !unsafe { libc::gmtime_r(&epoch, tm.as_mut_ptr()) }.is_null() {
                let t = unsafe { tm.assume_init() };
                return format!(
                    "{:04}-{:02}-{:02}T{:02}:{:02}:{:02}.{:03}Z",
                    t.tm_year + 1900,
                    t.tm_mon + 1,
                    t.tm_mday,
                    t.tm_hour,
                    t.tm_min,
                    t.tm_sec,
                    (seconds.fract() * 1000.0).round().min(999.0) as u32
                );
            }
        }
    }
    if value.len() == 20 && value.ends_with('Z') {
        return format!("{}.000Z", &value[..19]);
    }
    value.to_string()
}

pub fn now_iso() -> String {
    normalize_time(
        &SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_secs_f64()
            .to_string(),
    )
}

pub fn call_json(r: &CallRecord) -> Value {
    json!({"id":r.id,"index":r.index,"direction":r.direction,"state":r.state,"number":r.display_number(),"missed":r.missed,
        "androidId":r.android_id,"startedAt":r.started_at,"updatedAt":r.updated_at,"endedAt":r.ended_at,"terminal":r.is_terminal()})
}

pub fn line_number_key(number: Option<&str>) -> Option<String> {
    let raw = number?.trim();
    if raw.len() > 64 {
        return None;
    }
    let digits: String = raw
        .chars()
        .filter(|c| !matches!(c, ' ' | '(' | ')' | '-' | '.'))
        .collect();
    let unsigned = digits.strip_prefix('+').unwrap_or(&digits);
    if !(7..=20).contains(&unsigned.len()) || !unsigned.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let suffix = unsigned
        .strip_prefix("86")
        .or_else(|| unsigned.strip_prefix("0086"));
    if let Some(cn) = suffix {
        if cn.len() == 11 && cn.starts_with('1') && cn.as_bytes()[1] >= b'3' {
            return Some(cn.to_string());
        }
    }
    Some(digits)
}

pub fn canonical_sim_slot(slot: Option<&str>) -> Option<String> {
    let trimmed = slot?.trim();
    let num = trimmed.strip_prefix("SIM ")?;
    let bytes = num.as_bytes();
    let valid = match bytes {
        [d] => (b'1'..=b'9').contains(d),
        [d1, d2] => (b'1'..=b'9').contains(d1) && (b'0'..=b'9').contains(d2),
        _ => false,
    };
    valid.then(|| trimmed.to_string())
}

fn line_conflicts(left: &SmsMessage, right: &SmsMessage) -> bool {
    if let (Some(a), Some(b)) = (left.sim_sub_id, right.sim_sub_id) {
        if a != b {
            return true;
        }
    }
    if let (Some(a), Some(b)) = (
        line_number_key(left.sim_number.as_deref()),
        line_number_key(right.sim_number.as_deref()),
    ) {
        if a != b {
            return true;
        }
    }
    if let (Some(a), Some(b)) = (
        canonical_sim_slot(left.sim_slot.as_deref()),
        canonical_sim_slot(right.sim_slot.as_deref()),
    ) {
        if a != b {
            return true;
        }
    }
    false
}

fn fill_sms_line(target: &mut SmsMessage, fallback: &SmsMessage) {
    if line_conflicts(target, fallback) {
        return;
    }
    if target
        .sim_slot
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .is_none()
    {
        target.sim_slot = fallback.sim_slot.clone();
    }
    if target.sim_sub_id.is_none() {
        target.sim_sub_id = fallback.sim_sub_id;
    }
    if target
        .sim_number
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .is_none()
    {
        target.sim_number = fallback.sim_number.clone();
    }
    if target
        .sim_carrier
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .is_none()
    {
        target.sim_carrier = fallback.sim_carrier.clone();
    }
}

pub fn sms_line_label(m: &SmsMessage) -> Option<String> {
    let slot = m
        .sim_slot
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let carrier = m
        .sim_carrier
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty());
    match (slot, carrier) {
        (Some(s), Some(c)) if !s.contains(c) => Some(format!("{s} · {c}")),
        (Some(s), _) => Some(s.to_string()),
        (None, Some(c)) => Some(c.to_string()),
        (None, None) => None,
    }
}

pub fn suggest_sim_slot_id(
    agent_id: Option<&str>,
    sender: &str,
    messages: &[SmsMessage],
    slots: &[SimSlot],
) -> Option<String> {
    let agent_id = agent_id.map(str::trim).filter(|s| !s.is_empty())?;
    let latest = messages
        .iter()
        .filter(|m| m.source_agent_id.as_deref() == Some(agent_id) && m.sender == sender)
        .max_by(|a, b| a.timestamp.cmp(&b.timestamp))?;
    let msg_num = line_number_key(latest.sim_number.as_deref());
    let msg_sub = latest
        .sim_sub_id
        .filter(|v| (0..i32::MAX as i64).contains(v));
    let msg_slot = canonical_sim_slot(latest.sim_slot.as_deref());
    let candidates: Vec<&SimSlot> = slots
        .iter()
        .filter(|s| !s.id.trim().is_empty())
        .collect();
    let matches: Vec<&SimSlot> = candidates
        .iter()
        .copied()
        .filter(|slot| {
            let live_num = line_number_key(Some(&slot.number));
            if let (Some(a), Some(b)) = (&msg_num, &live_num) {
                if a != b {
                    return false;
                }
            }
            let live_sub = (0..i32::MAX as i64)
                .contains(&slot.sub_id)
                .then_some(slot.sub_id);
            if let (Some(a), Some(b)) = (msg_sub, live_sub) {
                if a != b {
                    return false;
                }
            }
            if msg_sub.is_some() || msg_num.is_some() {
                return (msg_sub.is_some() && msg_sub == live_sub)
                    || (msg_num.is_some() && msg_num == live_num);
            }
            msg_slot.is_some() && msg_slot == slot.slot_title()
        })
        .collect();
    if matches.len() == 1
        && candidates
            .iter()
            .filter(|s| s.id == matches[0].id)
            .count()
            == 1
    {
        Some(matches[0].id.clone())
    } else {
        None
    }
}

pub fn sms_json(m: &SmsMessage) -> Value {
    json!({
        "id": m.identity(),
        "sender": m.sender,
        "content": m.content,
        "timestamp": m.timestamp,
        "deliveryId": m.delivery_id,
        "direction": m.direction,
        "outgoing": m.is_outgoing(),
        "simSlot": m.sim_slot,
        "simSubId": m.sim_sub_id,
        "simNumber": m.sim_number,
        "simCarrier": m.sim_carrier,
        "simLabel": sms_line_label(m),
    })
}

pub fn sim_slot_json(s: &SimSlot) -> Value {
    json!({
        "id": s.id,
        "label": s.label,
        "number": s.number,
        "shortLabel": s.short_label(),
        "displayName": s.display_name(),
        "slotTitle": s.slot_title(),
        "slotIndex": s.slot_index,
        "subId": s.sub_id,
        "carrierName": s.carrier_name,
        "default": s.default,
        "isDefaultVoice": s.is_default_voice,
        "isDefaultSms": s.is_default_sms,
    })
}

pub fn group_sms(
    messages: &[SmsMessage],
    agent_id: Option<&str>,
    slots: &[SimSlot],
) -> Vec<Value> {
    let mut seen = std::collections::HashSet::new();
    messages
        .iter()
        .filter(|m| seen.insert(&m.sender))
        .map(|m| {
            json!({
                "sender": m.sender,
                "preview": m.content,
                "timestamp": m.timestamp,
                "outgoing": m.is_outgoing(),
                "simLabel": sms_line_label(m),
                "suggestedSimId": suggest_sim_slot_id(agent_id, &m.sender, messages, slots),
            })
        })
        .collect()
}
