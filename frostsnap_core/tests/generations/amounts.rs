use super::*;
use bitcoin::{Amount, ScriptBuf, TxOut};
use frostsnap_core::{
    bitcoin_transaction::{LocalSpk, TransactionTemplate},
    tweak::{BitcoinBip32Path, NormalIndex},
    MasterAppkey, WireSignTask,
};

fn owner() -> LocalSpk {
    LocalSpk {
        master_appkey: MasterAppkey::derive_from_rootkey(g!(42 * G).normalize()),
        bip32_path: BitcoinBip32Path::external(NormalIndex::new(0).unwrap()),
    }
}

fn amounts(inputs: &[u64], outputs: &[u64]) -> TransactionTemplate {
    let mut tx = TransactionTemplate::new();
    for &n in inputs {
        tx.push_imaginary_owned_input(owner(), Amount::from_sat(n));
    }
    for &n in outputs {
        tx.push_foreign_output(TxOut {
            value: Amount::from_sat(n),
            script_pubkey: ScriptBuf::new(),
        });
    }
    tx
}

#[test]
fn input_total_cannot_overflow() {
    assert_eq!(amounts(&[u64::MAX, 2], &[1]).fee(), None);
}

#[test]
fn output_total_cannot_overflow() {
    assert_eq!(amounts(&[2], &[u64::MAX, 2]).fee(), None);
}

#[test]
fn an_unrepresentable_balance_is_never_a_valid_spend() {
    let tx = amounts(&[u64::MAX], &[1]);
    assert_eq!(
        tx.as_seen_by(owner().master_appkey).our_net_value(),
        i64::MIN
    );
    assert_eq!(tx.fee(), None);
    let max = Amount::MAX_MONEY.to_sat();
    assert_eq!(amounts(&[max], &[max - 1]).fee(), Some(1));
    assert_eq!(amounts(&[max, 1], &[max]).fee(), None);
}

#[test]
fn refuse_invalid_amounts_and_excess_inputs_before_approval() {
    let mut w = Wallet::new();
    let streams = w.standard();
    for count in [1, 2, 91] {
        let mut r = w.spend(&streams[0], 0, 1).message;
        let tx = amounts(&vec![u64::MAX; count], &[1]);
        r.group_sign_req.sign_task = WireSignTask::BitcoinTransaction(tx);
        w.refuse(&r);
    }
}
