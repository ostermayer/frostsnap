use crate::{nonce_stream::*, DeviceId};
use alloc::collections::*;

#[derive(Default, Clone, Debug, PartialEq)]
pub struct NonceCache {
    pub(crate) generations: crate::coordinator::generations::GenerationState,
    by_device: BTreeMap<DeviceId, BTreeMap<NonceStreamId, NonceStreamSegment>>,
}

impl NonceCache {
    pub(crate) fn drop_legacy_streams(&mut self, id: DeviceId) {
        self.by_device.remove(&id);
    }

    fn streams(&self, id: DeviceId) -> Option<&BTreeMap<NonceStreamId, NonceStreamSegment>> {
        match self.generations.devices.get(&id) {
            Some(view) => Some(&view.streams),
            None => self.by_device.get(&id),
        }
    }

    fn streams_mut(
        &mut self,
        id: DeviceId,
    ) -> Option<&mut BTreeMap<NonceStreamId, NonceStreamSegment>> {
        match self.generations.devices.get_mut(&id) {
            Some(view) => Some(&mut view.streams),
            None => self.by_device.get_mut(&id),
        }
    }

    pub fn extend_segment(
        &mut self,
        device_id: DeviceId,
        new_segment: NonceStreamSegment,
    ) -> Result<bool, NonceSegmentIncompatible> {
        // A no-op must not leave an unlogged stream in the cache.
        if new_segment.nonces.is_empty() {
            return Ok(false);
        }
        // Reject an invalid endpoint before allocating a device or stream.
        new_segment
            .index_after_last()
            .ok_or(NonceSegmentIncompatible::Overflows)?;
        let nonce_segments = self.by_device.entry(device_id).or_default();

        let segment = nonce_segments
            .entry(new_segment.stream_id)
            .or_insert(NonceStreamSegment {
                stream_id: new_segment.stream_id,
                nonces: Default::default(),
                index: 0,
            });

        segment.extend(new_segment)
    }

    pub fn check_can_extend(
        &self,
        device_id: DeviceId,
        new_segment: &NonceStreamSegment,
    ) -> Result<(), NonceSegmentIncompatible> {
        let current = self
            .by_device
            .get(&device_id)
            .and_then(|streams| streams.get(&new_segment.stream_id));
        if let Some(segment) = current {
            return segment.check_can_extend(new_segment);
        }
        new_segment
            .index_after_last()
            .ok_or(NonceSegmentIncompatible::Overflows)?;
        Ok(())
    }

    fn usable(&self, device: DeviceId, stream: &NonceStreamSegment) -> usize {
        if self.generations.devices.contains_key(&device) {
            crate::coordinator::generations::usable_count(stream)
        } else {
            stream.nonces.len()
        }
    }

    pub fn new_signing_session(
        &self,
        devices: &BTreeSet<DeviceId>,
        n_nonces: usize,
        used_streams: &BTreeSet<NonceStreamId>,
    ) -> Result<BTreeMap<DeviceId, SigningReqSubSegment>, NotEnoughNonces> {
        let mut nonces_chosen: BTreeMap<DeviceId, SigningReqSubSegment> = BTreeMap::default();

        for &device in devices {
            let by_device = self.streams(device).into_iter().flatten();
            let mut nonces_available = 0;
            for (stream_id, stream_segment) in by_device {
                if used_streams.contains(stream_id) {
                    continue;
                }
                if stream_segment.index_after_last().is_none() {
                    continue;
                }
                let usable = self.usable(device, stream_segment);
                if n_nonces > usable {
                    nonces_available = nonces_available.max(usable);
                    continue;
                }
                if let Some(sub_segment) = stream_segment.signing_req_sub_segment(n_nonces) {
                    nonces_chosen.insert(device, sub_segment);
                    break;
                }
            }

            if !nonces_chosen.contains_key(&device) {
                return Err(NotEnoughNonces {
                    device_id: device,
                    available: nonces_available,
                    need: n_nonces,
                });
            }
        }

        Ok(nonces_chosen)
    }

    pub(crate) fn stream_start(
        &self,
        device_id: DeviceId,
        stream_id: NonceStreamId,
    ) -> Option<u32> {
        Some(self.streams(device_id)?.get(&stream_id)?.index)
    }

    /// Returns whether a change happened or not
    pub fn consume(
        &mut self,
        device_id: DeviceId,
        stream_id: NonceStreamId,
        up_to_but_not_including: u32,
    ) -> bool {
        let legacy = !self.generations.devices.contains_key(&device_id);
        if let Some(device_streams) = self.streams_mut(device_id) {
            if let Some(local_segment) = device_streams.get_mut(&stream_id) {
                // A late v1 reply may have replaced the reserved window
                // with an earlier one. Advance to the original endpoint
                // even when the cached prefix no longer reaches it.
                if legacy && up_to_but_not_including > local_segment.index {
                    let used = (up_to_but_not_including - local_segment.index) as usize;
                    let cached = used.min(local_segment.nonces.len());
                    local_segment.nonces.drain(..cached);
                    local_segment.index = up_to_but_not_including;
                    return true;
                }
                return local_segment.delete_up_to(up_to_but_not_including);
            }
        }
        false
    }

    pub fn nonces_available(
        &self,
        device_id: DeviceId,
        used_streams: &BTreeSet<NonceStreamId>,
    ) -> BTreeMap<NonceStreamId, u32> {
        let mut available = BTreeMap::default();
        if let Some(streams) = self.streams(device_id) {
            for (stream_id, stream) in streams {
                if used_streams.contains(stream_id) {
                    continue;
                }
                let count = self.usable(device_id, stream);
                if count != 0 {
                    available.insert(*stream_id, count as u32);
                }
            }
        }

        available
    }

    pub fn generate_nonce_stream_opening_requests(
        &self,
        device_id: DeviceId,
        min_streams: usize,
        rng: &mut impl rand_core::RngCore,
    ) -> impl IntoIterator<Item = CoordNonceStreamState> {
        let mut stream_ids = vec![];
        if self.generations.devices.contains_key(&device_id) {
            return stream_ids;
        }
        let streams = self
            .by_device
            .get(&device_id)
            .cloned()
            .unwrap_or_default()
            .into_iter();
        let new_streams_needed = min_streams.saturating_sub(streams.len());
        for _ in 0..new_streams_needed {
            stream_ids.push(CoordNonceStreamState {
                stream_id: NonceStreamId::random(rng),
                index: 0,
                remaining: 0,
            });
        }

        for (stream_id, stream) in streams {
            stream_ids.push(CoordNonceStreamState {
                stream_id,
                index: stream.index,
                remaining: stream.nonces.len().try_into().unwrap(),
            })
        }

        stream_ids
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct NotEnoughNonces {
    device_id: DeviceId,
    available: usize,
    need: usize,
}

impl core::fmt::Display for NotEnoughNonces {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        let NotEnoughNonces {
            device_id,
            available,
            need,
        } = self;
        write!(f, "coordinator doesn't have enough nonces for {device_id}. It only has {available} but needs {need}")
    }
}

#[cfg(feature = "std")]
impl std::error::Error for NotEnoughNonces {}
