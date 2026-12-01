use alloc::collections::VecDeque;
use schnorr_fun::binonce;
#[derive(Debug, Clone, PartialEq, bincode::Encode, bincode::Decode)]
pub struct NonceStreamSegment {
    pub stream_id: NonceStreamId,
    pub nonces: VecDeque<binonce::Nonce>,
    pub index: u32,
}

#[derive(Debug, Clone, PartialEq, bincode::Encode, bincode::Decode)]
pub struct SigningReqSubSegment {
    pub segment: NonceStreamSegment,
    pub remaining: u32,
}

impl SigningReqSubSegment {
    pub fn coord_nonce_state(&self) -> CoordNonceStreamState {
        CoordNonceStreamState {
            stream_id: self.segment.stream_id,
            index: self.segment.index,
            remaining: self.remaining,
        }
    }
}

impl NonceStreamSegment {
    /// When a coordinator needs to make a signing request you take a prefix of nonces from the
    /// segment. You also need to know the "remaining" nonces in the segment so you can tell the
    /// device about it so it replenishes at the right point.j
    pub fn signing_req_sub_segment(&self, length: usize) -> Option<SigningReqSubSegment> {
        let remaining = self.nonces.len().checked_sub(length)?.try_into().ok()?;

        let segment = Self {
            stream_id: self.stream_id,
            nonces: self.nonces.iter().cloned().take(length).collect(),
            index: self.index,
        };

        Some(SigningReqSubSegment { remaining, segment })
    }

    pub fn index_after_last(&self) -> Option<u32> {
        self.index.checked_add(self.nonces.len().try_into().ok()?)
    }

    pub fn delete_up_to(&mut self, up_to_but_not_including: u32) -> bool {
        let mut changed = false;
        let to_delete = up_to_but_not_including.saturating_sub(self.index);
        debug_assert!(to_delete as usize <= self.nonces.len());
        debug_assert!((to_delete as usize + self.index as usize) < u32::MAX as usize);
        for _ in 0..to_delete {
            self.nonces.pop_front();
            self.index += 1;
            changed = true;
        }
        changed
    }

    /// Whether `offer` shows its device can't refill this segment: every nonce in it is used, and
    /// the device offers only nonces from before its index. Firmware that hands out nonces from its
    /// own index even when it's behind does that once sign requests it never signed use a stream up.
    pub fn cant_be_refilled_by(&self, offer: &NonceStreamSegment) -> bool {
        let offer_ends_before_us = offer
            .index_after_last()
            .is_some_and(|offer_end| offer_end <= self.index);
        self.nonces.is_empty() && !offer.nonces.is_empty() && offer_ends_before_us
    }

    /// Drops the nonces before `index`, so the segment starts at `index` or later.
    fn drop_before(&mut self, index: u32) {
        if index > self.index {
            let to_drop = ((index - self.index) as usize).min(self.nonces.len());
            self.nonces.drain(..to_drop);
            self.index = index;
        }
    }

    fn _extend(
        &self,
        mut other: NonceStreamSegment,
    ) -> Result<NonceStreamSegment, NonceSegmentIncompatible> {
        let mut curr = self.clone();
        if self.stream_id != other.stream_id {
            return Err(NonceSegmentIncompatible::StreamIdDontMatch);
        }
        other
            .index_after_last()
            .ok_or(NonceSegmentIncompatible::Overflows)?;
        // Never take back the nonces before our index: we've handed them out or used them. A device
        // whose state was rolled back can offer them again, and signing with them would reuse them.
        other.drop_before(self.index);

        let connect = if other.index > curr.index {
            curr.index + self.nonces.len() as u32 >= other.index
        } else {
            other.index + other.nonces.len() as u32 >= curr.index
        };

        if !connect || curr.nonces.is_empty() {
            return Ok(if curr.nonces.len() > other.nonces.len() {
                debug_assert!(false, "was unable to extend update");
                curr
            } else {
                other
            });
        }

        let new_start = self.index.min(other.index);
        let mut curr_end = self.index_after_last().expect("invariant") - 1;
        let other_end = other.index_after_last().unwrap() - 1;
        let new_end = curr_end.max(other_end);

        while curr.index > new_start {
            curr.index -= 1;
            let other_nonce = other.get_nonce(curr.index).expect("must exist");
            curr.nonces.push_front(other_nonce);
        }

        while curr_end < new_end {
            curr_end += 1;
            let other_nonce = other.get_nonce(curr_end).expect("must exist");
            curr.nonces.push_back(other_nonce);
        }

        assert_eq!(curr.index, new_start, "should start at the right place now");
        assert_eq!(
            curr.index_after_last().unwrap() - 1,
            new_end,
            "should end at the right place now"
        );

        Ok(curr)
    }

    pub fn extend(&mut self, other: NonceStreamSegment) -> Result<bool, NonceSegmentIncompatible> {
        let new = self._extend(other)?;
        if new != *self {
            *self = new;
            return Ok(true);
        }
        Ok(false)
    }

    pub fn check_can_extend(
        &self,
        other: &NonceStreamSegment,
    ) -> Result<(), NonceSegmentIncompatible> {
        self._extend(other.clone())?;
        Ok(())
    }

    fn get_nonce(&self, index: u32) -> Option<binonce::Nonce> {
        self.nonces
            .get(index.checked_sub(self.index)? as usize)
            .copied()
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum NonceSegmentIncompatible {
    StreamIdDontMatch,
    Overflows,
}

impl core::fmt::Display for NonceSegmentIncompatible {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        use NonceSegmentIncompatible::*;
        match self {
            StreamIdDontMatch => write!(f, "stream ids for nonce segments didn't match"),
            Overflows => write!(f, "the segment we are trying to connect overflows"),
        }
    }
}

#[cfg(feature = "std")]
impl std::error::Error for NonceSegmentIncompatible {}

/// A way to index nonces on a device.
/// Each device can produce a sequence of random nonces for any requested stream id
#[derive(Clone, Copy, PartialEq, PartialOrd, Ord, Eq, Hash)]
pub struct NonceStreamId(pub [u8; 16]);

impl NonceStreamId {
    pub fn random(rng: &mut impl rand_core::RngCore) -> Self {
        let mut bytes = [0u8; 16];
        rng.fill_bytes(&mut bytes);
        NonceStreamId(bytes)
    }
}

crate::impl_display_debug_serialize! {
    fn to_bytes(nonce_stream_id: &NonceStreamId) -> [u8;16] {
        nonce_stream_id.0
    }
}

crate::impl_fromstr_deserialize! {
    name => "nonce stream id",
    fn from_bytes(bytes: [u8;16]) -> NonceStreamId {
        NonceStreamId(bytes)
    }
}

#[derive(Debug, Clone, Copy, bincode::Encode, bincode::Decode, PartialEq)]
pub struct CoordNonceStreamState {
    pub stream_id: NonceStreamId,
    pub index: u32,
    pub remaining: u32,
}

#[cfg(test)]
pub(crate) mod test {
    use super::*;
    use schnorr_fun::frost::NonceKeyPair;

    /// The public nonce at `index`, different for every index.
    fn nonce(index: u32) -> binonce::Nonce {
        let byte = u8::try_from(index + 1).expect("small index");
        let secret = binonce::SecretNonce::from_bytes([byte; 64]).unwrap();
        NonceKeyPair::from_secret(secret).public()
    }

    /// The segment of the `len` nonces from `index`.
    pub(crate) fn segment((index, len): (u32, u32)) -> NonceStreamSegment {
        NonceStreamSegment {
            stream_id: NonceStreamId([1; 16]),
            nonces: (index..index + len).map(nonce).collect(),
            index,
        }
    }

    /// Extends the segment `curr` with `other`, both given as (start, length), and returns the
    /// start and length of the result.
    fn extend(curr: (u32, u32), other: (u32, u32)) -> (u32, u32) {
        let mut curr = segment(curr);
        let other = segment(other);
        curr.check_can_extend(&other).unwrap();
        curr.extend(other).unwrap();
        let extended = (curr.index, curr.nonces.len() as u32);
        assert_eq!(curr, segment(extended), "every nonce is at its own index");
        extended
    }

    #[test]
    fn a_segment_never_takes_back_nonces_before_its_index() {
        assert_eq!(extend((50, 10), (10, 60)), (50, 20));
        assert_eq!(extend((50, 10), (10, 50)), (50, 10));
        assert_eq!(extend((50, 10), (10, 10)), (50, 10));
    }

    #[test]
    fn a_used_up_segment_never_takes_back_nonces_before_its_index() {
        assert_eq!(extend((50, 0), (10, 45)), (50, 5));
        assert_eq!(extend((50, 0), (10, 10)), (50, 0));
    }

    #[test]
    fn a_new_segment_takes_the_nonces_it_is_given() {
        assert_eq!(extend((0, 0), (0, 10)), (0, 10));
        assert_eq!(extend((0, 0), (30, 10)), (30, 10));
    }

    #[test]
    fn a_segment_is_replenished_from_its_end() {
        assert_eq!(extend((50, 3), (50, 10)), (50, 10));
        assert_eq!(extend((50, 3), (53, 10)), (50, 13));
        assert_eq!(extend((50, 0), (50, 10)), (50, 10));
    }

    #[test]
    fn a_segment_behind_the_device_takes_its_nonces() {
        assert_eq!(extend((10, 10), (15, 10)), (10, 15));
        assert_eq!(extend((10, 2), (50, 10)), (50, 10));
        assert_eq!(extend((10, 0), (50, 10)), (50, 10));
    }

    #[test]
    fn only_a_used_up_segment_offered_nothing_past_its_index_cant_be_refilled() {
        let cant_be_refilled = |curr, offer| segment(curr).cant_be_refilled_by(&segment(offer));
        assert!(cant_be_refilled((20, 0), (10, 10)));
        assert!(cant_be_refilled((20, 0), (5, 10)));
        assert!(
            !cant_be_refilled((20, 0), (11, 10)),
            "it reaches past our index"
        );
        assert!(
            !cant_be_refilled((20, 0), (20, 10)),
            "it refills from our index"
        );
        assert!(!cant_be_refilled((20, 1), (10, 10)), "we have a nonce left");
        assert!(!cant_be_refilled((0, 0), (0, 10)), "a new segment");
        assert!(
            !cant_be_refilled((20, 0), (10, 0)),
            "an empty offer says nothing"
        );
    }
}
