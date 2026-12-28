use super::*;
use airsim_protocol::CallStatus;
use std::io::{Read, Write};
use std::net::{Ipv4Addr, TcpStream};

pub(super) fn record(
    id: String,
    direction: &str,
    state: &str,
    number: &str,
    android_id: Option<String>,
) -> CallRecord {
    CallRecord {
        source_agent_id: None,
        id,
        index: 0,
        direction: direction.into(),
        state: state.into(),
        number: Some(number.into()),
        missed: false,
        android_id,
        started_at: Some(store::now_iso()),
        updated_at: Some(store::now_iso()),
        ended_at: None,
    }
}

impl App {
    pub(super) fn reset_call(&self, s: &mut State) {
        if let Some(call) = s.call.take() {
            s.blocked_id = call.id;
        }
        s.awaiting = None;
        s.answered = false;
        s.muted = false;
        s.pcm_ready = false;
        s.pcm_attempts = 0;
        s.pcm_retry = None;
        s.pcm_deadline = None;
        s.epoch += 1;
        self.audio.stop();
        self.audio.set_muted(false);
    }

    pub(super) fn apply_status(&self, s: &mut State, status: CallStatus) {
        let history = status.history.unwrap_or_default();
        let ended = history
            .iter()
            .any(|r| r.is_terminal() && s.call.as_ref().is_some_and(|c| c.id == r.id));
        let changed = !history.is_empty() || status.active.is_some();
        for r in history {
            s.store.upsert(r);
        }
        if ended {
            self.reset_call(s);
        }
        let active = status.active.filter(|r| {
            !r.id.is_empty() && !r.state.is_empty() && r.id != s.blocked_id && !r.is_terminal()
        });
        if let Some(deadline) = s.awaiting {
            let matches = active.as_ref().is_some_and(|a| {
                a.direction == "outgoing"
                    && a.number
                        .as_deref()
                        .map(sanitize_number)
                        .filter(|n| !n.is_empty())
                        == s.call.as_ref().and_then(|c| c.number.clone())
            });
            if matches && Instant::now() < deadline {
                s.awaiting = None;
            } else if Instant::now() >= deadline || active.is_some() {
                self.reset_call(s);
                s.error = "无法确认原拨号，请在安卓端检查，勿重复拨号".into();
            } else {
                if changed {
                    let _ = self.save(&s.store);
                }
                return;
            }
        } else if let Some(old) = s.call.as_ref() {
            if !active.as_ref().is_some_and(|a| {
                a.id == old.id && (old.android_id.is_none() || old.android_id == a.android_id)
            }) {
                self.reset_call(s);
            }
        }
        if let Some(a) = active {
            let ringing = a.is_ringing();
            if ringing || s.call.is_some() {
                if !ringing && !s.answered {
                    // Answered on the Android handset or another client. Never take over its microphone.
                    self.reset_call(s);
                } else if !ringing || !s.answered {
                    if a.state != "active" && s.call.as_ref().is_some_and(|c| c.state == "active") {
                        // Even a handshake still waiting for READY belongs to the pre-hold session.
                        s.epoch += 1;
                        self.audio.stop();
                        s.pcm_ready = false;
                        s.pcm_attempts = 0;
                        s.pcm_deadline = None;
                        s.pcm_retry = None;
                    }
                    s.call = Some(a.clone());
                }
            }
            s.store.upsert(a);
        }
        if changed {
            if let Err(e) = self.save(&s.store) {
                s.error = e;
            }
        }
    }

    pub fn dial(&self, number: &str) -> Result<(), String> {
        self.dial_with_sim(number, None)
    }

    pub fn dial_with_sim(&self, number: &str, sim_account: Option<&str>) -> Result<(), String> {
        let _guard = self
            .command
            .try_lock()
            .map_err(|_| "操作正在执行，请勿重复拨号")?;
        let sim_account = sim_account.map(str::trim).filter(|v| !v.is_empty());
        if number.is_empty() || sanitize_number(number) != number {
            return Err("请检查拨号号码".into());
        }
        let (client, owned) = {
            let s = self.state.lock().unwrap();
            if s.call.is_some() {
                return Err("已有通话".into());
            }
            if let Some(id) = sim_account {
                let matches = s.sim_slots.iter().filter(|slot| slot.id == id).count();
                if matches != 1 {
                    return Err("所选 SIM 卡已变化，请重新选择".into());
                }
            }
            (s.client.clone(), s.owned)
        };
        let ids = if self.mock {
            Some(("mock".into(), Uuid::new_v4().to_string()))
        } else {
            client
                .ok_or("尚未连接安卓")?
                .dial_with_sim(number, owned, sim_account)
                .map_err(|e| e.to_string())?
        };
        let mut s = self.state.lock().unwrap();
        let (backend, android) = match ids {
            Some((android, backend)) => (backend, Some(android)),
            None => {
                s.awaiting = Some(Instant::now() + Duration::from_secs(12));
                (format!("out-{}", Uuid::new_v4()), None)
            }
        };
        let call = record(
            backend,
            "outgoing",
            if self.mock { "active" } else { "dialing" },
            number,
            android,
        );
        s.epoch += 1;
        s.revision = 0;
        s.answered = true;
        s.error.clear();
        s.pcm_ready = self.mock;
        if s.awaiting.is_none() {
            s.store.upsert(call.clone());
        }
        s.call = Some(call);
        if let Err(e) = self.save(&s.store) {
            s.error = e;
        }
        Ok(())
    }

    pub fn control(
        &self,
        action: &str,
        id: &str,
        digit: &str,
        muted: Option<bool>,
    ) -> Result<(), String> {
        let _guard = self.command.lock().unwrap();
        let client = {
            let mut s = self.state.lock().unwrap();
            let call = s
                .call
                .as_ref()
                .filter(|c| !id.is_empty() && c.id == id && !c.is_terminal())
                .ok_or("通话已结束或已切换")?;
            if s.awaiting.is_some() {
                return Err("等待安卓确认通话身份，请稍后重试".into());
            }
            match action {
                "answer" | "reject" if call.is_ringing() && !s.answered => (),
                "hangup" if s.answered => (),
                "dtmf"
                    if call.state == "active"
                        && digit.len() == 1
                        && "0123456789*#".contains(digit) => {}
                "mute" if s.answered => {
                    let value = muted.ok_or("静音状态无效")?;
                    self.audio.set_muted(value);
                    s.muted = value;
                    return Ok(());
                }
                _ => return Err("当前通话不支持此操作".into()),
            }
            s.client.clone()
        };
        if !self.mock {
            let client = client.ok_or("尚未连接安卓")?;
            match action {
                "answer" => client.answer(id),
                "reject" => client.reject(id),
                "hangup" => client.hangup(id),
                "dtmf" => client.dtmf(digit, id),
                _ => unreachable!(),
            }
            .map_err(|e| e.to_string())?;
        }
        if action == "dtmf" {
            return Ok(());
        }
        let mut s = self.state.lock().unwrap();
        s.epoch += 1;
        s.revision = 0;
        if action == "answer" {
            s.answered = true;
            s.pcm_ready = self.mock;
            s.call.as_mut().unwrap().state = if self.mock { "active" } else { "answering" }.into();
        } else {
            let mut call = s.call.clone().unwrap();
            call.state = "ended".into();
            call.ended_at = Some(store::now_iso());
            self.reset_call(&mut s);
            s.store.upsert(call);
            if let Err(e) = self.save(&s.store) {
                s.error = e;
            }
        }
        Ok(())
    }

    pub fn start_incoming_mock(&self, number: &str) {
        if !self.mock {
            return;
        }
        let mut s = self.state.lock().unwrap();
        self.reset_call(&mut s);
        s.call = Some(record(
            Uuid::new_v4().to_string(),
            "incoming",
            "incoming",
            number,
            Some("mock".into()),
        ));
    }

    // One media worker per app. A stalled handshake must not block the call
    // control thread, and a late READY cannot start audio for a different call.
    pub fn pump(&self) {
        if self.mock {
            return;
        }
        let (client, epoch, scoped, agent, id, android, retry) = {
            let mut s = self.state.lock().unwrap();
            let Some(client) = s.client.clone() else {
                return;
            };
            if !s.answered
                || s.awaiting.is_some()
                || !s.call.as_ref().is_some_and(|c| c.state == "active")
            {
                return;
            }
            if s.pcm_ready {
                if self.audio.running() {
                    // Only a stream that survives the recovery window earns a new retry budget.
                    if s.pcm_deadline.is_some_and(|t| Instant::now() >= t) {
                        s.pcm_attempts = 0;
                        s.pcm_deadline = None;
                    }
                    return;
                }
                s.pcm_ready = false;
                s.error = "语音链路中断".into();
                s.pcm_attempts += 1;
                s.pcm_deadline
                    .get_or_insert_with(|| Instant::now() + Duration::from_secs(12));
            }
            if s.pcm_attempts >= 4
                || (s.pcm_attempts > 0 && !s.scoped)
                || s.pcm_deadline.is_some_and(|t| Instant::now() >= t)
                || s.pcm_retry.is_some_and(|t| Instant::now() < t)
            {
                return;
            }
            let call = s.call.as_ref().unwrap();
            let android = call.android_id.clone().unwrap_or_default();
            if s.scoped && android.is_empty() {
                return;
            }
            (
                client,
                s.epoch,
                s.scoped,
                s.store.pairing.as_ref().unwrap().agent_id.clone(),
                call.id.clone(),
                android,
                s.pcm_attempts > 0,
            )
        };
        let result = (|| {
            if retry
                && !client
                    .confirm_active(&id, &android)
                    .map_err(|e| e.to_string())?
            {
                return Err("原通话已不可用".into());
            }
            let line = if scoped {
                client.pcm_call_handshake_line(&agent, &id, &android)
            } else {
                client.pcm_handshake_line()
            }
            .map_err(|e| e.to_string())?;
            connect_pcm(client.endpoint(), line.as_bytes())
        })();
        let _guard = self.command.lock().unwrap();
        let mut s = self.state.lock().unwrap();
        if s.epoch != epoch
            || !s.call.as_ref().is_some_and(|c| {
                c.id == id
                    && c.state == "active"
                    && c.android_id.as_deref().unwrap_or("") == android
            })
            || s.pcm_deadline.is_some_and(|t| Instant::now() >= t)
        {
            return;
        }
        self.audio.set_muted(s.muted);
        match result.and_then(|stream| self.audio.start(stream)) {
            Ok(()) => {
                s.pcm_ready = true;
                s.pcm_retry = None;
                s.error.clear();
            }
            Err(e) => {
                s.error = e;
                s.pcm_deadline
                    .get_or_insert_with(|| Instant::now() + Duration::from_secs(12));
                s.pcm_retry = Some(Instant::now() + Duration::from_millis(250 << s.pcm_attempts));
                s.pcm_attempts += 1;
            }
        }
    }
}

fn connect_pcm(ep: &Endpoint, line: &[u8]) -> Result<TcpStream, String> {
    let host = ep.host.parse::<Ipv4Addr>().map_err(|_| "无效 PCM 地址")?;
    let timeout = Duration::from_secs(4);
    let mut stream = TcpStream::connect_timeout(&(host, ep.pcm_port).into(), timeout)
        .map_err(|_| "无法连接 PCM")?;
    let _ = stream.set_nodelay(true);
    stream
        .set_write_timeout(Some(timeout))
        .map_err(|e| e.to_string())?;
    stream.write_all(line).map_err(|_| "无法发送 PCM 握手")?;
    let mut ready = [0u8; 11];
    let end = Instant::now() + timeout;
    let mut n = 0;
    while n < ready.len() {
        let left = end
            .checked_duration_since(Instant::now())
            .ok_or("PCM 握手超时")?;
        stream
            .set_read_timeout(Some(left))
            .map_err(|e| e.to_string())?;
        let read = stream
            .read(&mut ready[n..])
            .map_err(|_| "未收到 PCM 确认")?;
        if read == 0 {
            return Err("PCM 连接已关闭".into());
        }
        n += read;
    }
    if &ready != b"AIRSIMREADY" {
        return Err("PCM 握手被拒绝".into());
    }
    Ok(stream)
}
