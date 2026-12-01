use crate::{nonce_stream::*, DeviceId};
use alloc::collections::*;
use alloc::vec::Vec;

#[derive(Default, Clone, Debug, PartialEq)]
pub struct NonceCache {
    by_device: BTreeMap<DeviceId, BTreeMap<NonceStreamId, NonceStreamSegment>>,
    /// Streams their device can't refill. They're never used or extended again, and a fresh stream
    /// takes each one's place. Their segments stay, so their used nonces are never offered again.
    retired: BTreeSet<(DeviceId, NonceStreamId)>,
}

impl NonceCache {
    /// Returns whether a change happened. A stream `new_segment` shows its device can't refill is
    /// retired, which is a change.
    pub fn extend_segment(
        &mut self,
        device_id: DeviceId,
        new_segment: NonceStreamSegment,
    ) -> Result<bool, NonceSegmentIncompatible> {
        let stream = (device_id, new_segment.stream_id);
        if self.retired.contains(&stream) {
            return Ok(false);
        }
        let nonce_segments = self.by_device.entry(device_id).or_default();

        let segment = nonce_segments
            .entry(new_segment.stream_id)
            .or_insert(NonceStreamSegment {
                stream_id: new_segment.stream_id,
                nonces: Default::default(),
                index: 0,
            });

        if segment.cant_be_refilled_by(&new_segment) {
            self.retired.insert(stream);
            return Ok(true);
        }
        segment.extend(new_segment)
    }

    /// The streams of `device_id` that aren't retired.
    fn live_streams(
        &self,
        device_id: DeviceId,
    ) -> impl Iterator<Item = (&NonceStreamId, &NonceStreamSegment)> + '_ {
        self.by_device
            .get(&device_id)
            .into_iter()
            .flatten()
            .filter(move |(stream_id, _)| !self.retired.contains(&(device_id, **stream_id)))
    }

    pub fn check_can_extend(
        &self,
        device_id: DeviceId,
        new_segment: &NonceStreamSegment,
    ) -> Result<(), NonceSegmentIncompatible> {
        match self.by_device.get(&device_id) {
            Some(device_segments) => match device_segments.get(&new_segment.stream_id) {
                Some(segment) => segment.check_can_extend(new_segment),
                None => Ok(()),
            },
            None => Ok(()),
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
            let mut nonces_available = 0;
            for (stream_id, stream_segment) in self.live_streams(device) {
                if used_streams.contains(stream_id) {
                    continue;
                }
                if stream_segment.index_after_last().is_none() {
                    continue;
                }
                if let Some(sub_segment) = stream_segment.signing_req_sub_segment(n_nonces) {
                    nonces_chosen.insert(device, sub_segment);
                    break;
                } else {
                    nonces_available = nonces_available.max(stream_segment.nonces.len());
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
        Some(self.by_device.get(&device_id)?.get(&stream_id)?.index)
    }

    /// Returns whether a change happened or not
    pub fn consume(
        &mut self,
        device_id: DeviceId,
        stream_id: NonceStreamId,
        up_to_but_not_including: u32,
    ) -> bool {
        if let Some(device_streams) = self.by_device.get_mut(&device_id) {
            if let Some(local_segment) = device_streams.get_mut(&stream_id) {
                assert!(
                    local_segment.index <= up_to_but_not_including,
                    "tried to consume no nonces since counter {} was greater than consumption point {}",
                    local_segment.index,
                    up_to_but_not_including
                );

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
        for (stream_id, stream) in self.live_streams(device_id) {
            if used_streams.contains(stream_id) {
                continue;
            }
            if !stream.nonces.is_empty() {
                available.insert(*stream_id, stream.nonces.len() as u32);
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
        let streams: Vec<_> = self.live_streams(device_id).collect();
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
                stream_id: *stream_id,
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

#[cfg(test)]
mod test {
    use super::*;
    use crate::nonce_stream::test::segment;
    use rand_chacha::{rand_core::SeedableRng, ChaCha20Rng};

    const DEVICE: DeviceId = DeviceId([2; 33]);

    /// A cache holding one stream for `DEVICE` whose nonces are all used up to `index`.
    fn used_up_to(index: u32) -> (NonceCache, NonceStreamId) {
        let mut cache = NonceCache::default();
        let fresh = segment((0, index));
        let stream_id = fresh.stream_id;
        cache.extend_segment(DEVICE, fresh).unwrap();
        cache.consume(DEVICE, stream_id, index);
        (cache, stream_id)
    }

    fn opening_requests(cache: &NonceCache, min_streams: usize) -> Vec<CoordNonceStreamState> {
        let mut rng = ChaCha20Rng::from_seed([3; 32]);
        cache
            .generate_nonce_stream_opening_requests(DEVICE, min_streams, &mut rng)
            .into_iter()
            .collect()
    }

    #[test]
    fn a_stream_its_device_cant_refill_is_retired_and_replaced() {
        let (mut cache, stream_id) = used_up_to(10);
        assert_eq!(cache.extend_segment(DEVICE, segment((0, 10))), Ok(true));

        let requests = opening_requests(&cache, 1);
        assert_eq!(requests.len(), 1);
        assert_ne!(requests[0].stream_id, stream_id);
        assert_eq!((requests[0].index, requests[0].remaining), (0, 0));
    }

    #[test]
    fn a_retired_stream_takes_no_more_nonces() {
        let (mut cache, stream_id) = used_up_to(10);
        cache.extend_segment(DEVICE, segment((0, 10))).unwrap();

        assert_eq!(cache.extend_segment(DEVICE, segment((10, 10))), Ok(false));
        assert_eq!(
            cache.nonces_available(DEVICE, &BTreeSet::new()),
            BTreeMap::new()
        );
        assert_eq!(cache.stream_start(DEVICE, stream_id), Some(10));
    }

    #[test]
    fn a_used_up_stream_refilled_from_its_index_stays() {
        let (mut cache, stream_id) = used_up_to(10);
        assert_eq!(cache.extend_segment(DEVICE, segment((10, 10))), Ok(true));

        let available = cache.nonces_available(DEVICE, &BTreeSet::new());
        assert_eq!(available, BTreeMap::from([(stream_id, 10)]));
        let requests = opening_requests(&cache, 1);
        assert_eq!(requests.len(), 1);
        assert_eq!(requests[0].stream_id, stream_id);
    }
}
