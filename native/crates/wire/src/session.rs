//! Optional multiplexed guest port. Transport owns framing and approved limits.
//! Never reclaim a lane on CancelAck. Quiescent certifies physical cessation.
#[derive(Clone, Debug, Eq, PartialEq, Hash)]
pub enum Initiator {
    Host,
    Guest,
}
#[derive(Clone, Debug, Eq, PartialEq, Hash)]
pub struct Key {
    pub epoch: Vec<u8>,
    pub initiator: Initiator,
    pub stream_id: u64,
}
pub struct Lane {
    pub id: String,
    pub max_in_flight: u32,
    pub max_pending_bytes: u64,
    pub affinity: String,
    pub on_cancel: String,
}
pub struct Selection {
    pub epoch: Vec<u8>,
    pub release_id: String,
    pub lanes: Vec<Lane>,
    pub codec: String,
    pub representations: Vec<String>,
    pub attachments: Vec<String>,
    pub initiators: Vec<Initiator>,
    pub max_frame_bytes: u64,
    pub max_pending_bytes: u64,
    pub max_items: u64,
    pub control_bytes: u64,
}
pub enum Event {
    Open {
        lane: String,
        attempt_id: String,
        payload: Vec<u8>,
    },
    Credit {
        items: u64,
        bytes: u64,
    },
    Data(Vec<u8>),
    Gap(Vec<u8>),
    Attachment {
        id: String,
        representation: String,
        total_bytes: u64,
        offset: u64,
        final_chunk: bool,
        raw: Vec<u8>,
    },
    Cancel,
    CancelAck,
    Terminal(Vec<u8>),
    Quiescent,
    Release(String),
    Lease,
    Revoke,
    Close,
}
pub struct Frame {
    pub key: Key,
    pub sequence: u64,
    pub event: Event,
}
pub trait SessionPort {
    type Error;
    fn ready(&mut self, selection: Selection) -> Result<(), Self::Error>;
    fn enqueue(&mut self, frame: Frame) -> Result<(), Self::Error>;
    fn poll_output(&mut self) -> Result<Option<Frame>, Self::Error>;
}
