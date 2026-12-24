"""A policy vault's life on a local chain, with real proofs and the EVM verifier: e2e.py

What is real: the live chain's own code of Safe, Safe7579, the EntryPoint and the history contract (read into
`test/fixtures/codes.json`); the contracts of `src/`; the user's policies, signatures and keystore proofs; and the
verifier, `RootCheck` and `RootSettle` of `onchain/evm`, deployed from the key's code and checked against its deployment
hash. Each proof is brought to it as a sender would: its segments, its batches, then `prove`, each a transaction of at
most 32M gas, the most a Robinhood Chain transaction executes.

What stands in: `ArbSys` answers with the node's block number; each header's hash is put in the history contract, as
the EIP-2935 system call would (anvil runs none on cancun); and the store's code is placed at its fixed address, its
constructor run there.

The prover takes about 6.5 GiB of memory a proof: run it where that much is free.
"""
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.request

from Crypto.Hash import keccak

HERE = os.path.dirname(os.path.abspath(__file__))
KS = os.path.dirname(HERE)
CAST = shutil.which("cast") or "cast"
VAULT = f"{KS}/keystore/host/target/release/vault"
EVM = f"{KS}/keystore/host/target/release/evm"
EVM_DIR = f"{KS}/onchain/evm"
TX_GAS = 32_000_000
CALL_BYTES = 94_000
URL = "http://127.0.0.1:8599"
STORE = open(f"{KS}/keystore/store-address").read().strip()
ARB_SYS = "0x" + "64".rjust(40, "0")
FACTORY_OF_TEST = "0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266"  # anvil's first account, which sends everything
USER_OP = "(address,uint256,bytes,bytes,bytes32,uint256,bytes32,bytes,bytes)"
WORK = tempfile.mkdtemp(prefix="policy-vault-")


def rpc(method, *params):
    body = json.dumps(dict(jsonrpc="2.0", id=1, method=method, params=params)).encode()
    request = urllib.request.Request(URL, body, {"content-type": "application/json"})
    answer = json.load(urllib.request.urlopen(request, timeout=60))
    if "error" in answer:
        raise RuntimeError(answer["error"])
    return answer["result"]


def hash256(data):
    return keccak.new(digest_bits=256, data=data).digest()


def run(*command):
    out = subprocess.run(command, capture_output=True, text=True)
    if out.returncode:
        raise RuntimeError(f"{command[:4]} exit {out.returncode}: {out.stderr or out.stdout}")
    return out.stdout.strip()


def encoded(signature, *arguments):
    return run(CAST, "calldata", signature, *map(str, arguments))


def call(to, signature, *arguments, block="latest"):
    data = rpc("eth_call", dict(to=to, data=encoded(signature.split(")(")[0] + ")" if ")(" in signature else signature, *arguments)), block)
    return run(CAST, "decode-abi", signature, data) if ")(" in signature else data


def send(to, data, gas=TX_GAS):
    """A transaction and its receipt, whatever became of it."""
    sent = rpc("eth_sendTransaction", dict(**{"from": FACTORY_OF_TEST}, data=data, gas=hex(gas), **({"to": to} if to else {})))
    while not (receipt := rpc("eth_getTransactionReceipt", sent)):
        time.sleep(0.02)
    return receipt


def creation(name, *arguments, out=f"{HERE}/out"):
    code = json.load(open(f"{out}/{name}.sol/{name}.json"))["bytecode"]["object"]
    return code + "".join(a[2:].lower().rjust(64, "0") for a in arguments)


def word(n):
    return n.to_bytes(32, "big")


def padded(data):
    return word(len(data)) + data + bytes(-len(data) % 32)


def abi(*arguments):
    """ABI encoding of (kind, value) pairs: uint, bytes32, bytes, uint[] and bytes[]."""
    heads, tails = [], b""
    for kind, value in arguments:
        if kind == "uint":
            heads.append(word(value))
        elif kind == "bytes32":
            heads.append(value)
        else:
            heads.append(None)
    out = b""
    for (kind, value), head_ in zip(arguments, heads):
        if head_ is not None:
            out += head_
            continue
        out += word(32 * len(arguments) + len(tails))
        if kind == "bytes":
            tails += padded(value)
        elif kind == "uint[]":
            tails += word(len(value)) + b"".join(map(word, value))
        elif kind == "bytes[]":
            inner, body = b"", b""
            for item in value:
                inner += word(32 * len(value) + len(body))
                body += padded(item)
            tails += word(len(value)) + inner + body
    return out + tails


def calldata(signature, *arguments):
    return "0x" + (hash256(signature.encode())[:4] + abi(*arguments)).hex()


def mined_ok(receipt, what):
    """The gas of a transaction that succeeded. Each is sent with a limit of TX_GAS, so one that needs more fails."""
    assert receipt["status"] == "0x1", what
    return int(receipt["gasUsed"], 16)


def deploy(name, *arguments):
    receipt = send(None, creation(name, *arguments))
    assert receipt["status"] == "0x1", name
    return receipt["contractAddress"]


def rlp(item):
    if isinstance(item, list):
        body = b"".join(map(rlp, item))
        return head(0xC0, body) + body
    return item if len(item) == 1 and item[0] < 0x80 else head(0x80, item) + item


def head(base, body):
    if len(body) < 56:
        return bytes([base + len(body)])
    size = len(body).to_bytes((len(body).bit_length() + 7) // 8, "big")
    return bytes([base + 55 + len(size)]) + size


def header_of(number):
    """A block's header, and its hash put where the history contract keeps it."""
    block = rpc("eth_getBlockByNumber", hex(number), False)
    fixed = lambda name: bytes.fromhex(block[name][2:])
    integer = lambda name: (lambda n: n.to_bytes((n.bit_length() + 7) // 8, "big"))(int(block[name], 16))
    fields = [fixed(n) for n in ("parentHash", "sha3Uncles", "miner", "stateRoot", "transactionsRoot", "receiptsRoot", "logsBloom")]
    fields += [integer(n) for n in ("difficulty", "number", "gasLimit", "gasUsed", "timestamp")]
    fields += [fixed("extraData"), fixed("mixHash"), fixed("nonce")]
    for name in ("baseFeePerGas", "withdrawalsRoot", "blobGasUsed", "excessBlobGas", "parentBeaconBlockRoot", "requestsHash"):
        if name in block:
            fields.append(fixed(name) if name.endswith(("Root", "Hash")) else integer(name))
    header = rlp(fields)
    assert hash256(header).hex() == block["hash"][2:], "the header is the block's"
    rpc("anvil_setStorageAt", CODES["history"]["address"], hex(number % 393168), block["hash"])
    return "0x" + header.hex(), block


def state_of(number, slot):
    """What a node says of the user's entry at a block, for the owner's tool. This node proves its last block only."""
    proof = rpc("eth_getProof", STORE, [slot], hex(number))
    value = "0x" + proof["storageProof"][0]["value"][2:].rjust(64, "0")
    path = f"{WORK}/state{number}.json"
    root = rpc("eth_getBlockByNumber", hex(number), False)["stateRoot"]
    assert hash256(bytes.fromhex(proof["accountProof"][0][2:])).hex() == root[2:], "the proof is of the block"
    json.dump(dict(slot=slot, value=value, stateRoot=root, proof=proof), open(path, "w"))
    return path


def deploy_verifier():
    """RootCheck from the key's code in chunks of a zero byte then a part, checked against the deployment hash, and
    RootSettle over it."""
    code = open(f"{EVM_DIR}/fixture/code.bin", "rb").read()
    meta = json.load(open(f"{EVM_DIR}/fixture/meta.json"))
    chunks = []
    for at in range(0, len(code), 24575):
        part = code[at:at + 24575]
        init = bytes([0x61]) + (len(part) + 1).to_bytes(2, "big") + bytes.fromhex("80600c6000396000f300") + part
        receipt = send(None, "0x" + init.hex())
        mined_ok(receipt, "a code chunk")
        chunks.append(int(receipt["contractAddress"], 16))
    arguments = abi(
        ("uint[]", chunks),
        ("uint[]", meta["starts"]),
        ("uint", meta["registers"]),
        ("uint", meta["statement"]),
        ("uint", meta["values"]),
        ("bytes32", bytes.fromhex(meta["deployment_hash"][2:])),
    )
    receipt = send(None, creation("RootCheck", out=f"{EVM_DIR}/out") + arguments.hex())
    print(f"    RootCheck: {len(chunks)} chunks, created in {mined_ok(receipt, 'RootCheck')} gas")
    check = receipt["contractAddress"]
    assert call(check, "deploymentHash()") == meta["deployment_hash"]
    settle = deploy_from(f"{EVM_DIR}/out", "RootSettle", check)
    return check, settle, meta["deployment_hash"]


def deploy_from(out, name, *arguments):
    receipt = send(None, creation(name, *arguments, out=out))
    mined_ok(receipt, name)
    return receipt["contractAddress"]


def verify(kind, *arguments):
    """The owner proves; anyone brings the proof to the verifier: its segments, its batches, then the statement."""
    folder, out = tempfile.mkdtemp(dir=WORK), tempfile.mkdtemp(dir=WORK)
    begin = time.time()
    run(VAULT, kind, *map(str, arguments), folder)
    proven = time.time()
    run(EVM, folder, out, "--calls-only")
    meta = json.load(open(f"{out}/meta.json"))
    assert meta["deployment_hash"] == DEPLOYMENT, "the proof is of the deployed key"
    read = lambda name: open(f"{out}/{name}", "rb").read()
    first = read("first.bin")
    gas = []
    receipt = send(CHECK, calldata("start(bytes,bytes,bytes)", ("bytes", first), ("bytes", read("seg0.messages.bin")), ("bytes", read("seg0.sums.bin"))))
    gas.append(mined_ok(receipt, "segment 0"))
    first_hash = hash256(first)
    for i in range(1, len(meta["segments"])):
        receipt = send(CHECK, calldata(
            "step(bytes32,bytes,bytes,bytes)",
            ("bytes32", first_hash),
            ("bytes", read(f"seg{i}.snapshot.bin")),
            ("bytes", read(f"seg{i}.messages.bin")),
            ("bytes", read(f"seg{i}.sums.bin")),
        ))
        gas.append(mined_ok(receipt, f"segment {i}"))
    run_id = "0x" + hash256(bytes(12) + bytes.fromhex(FACTORY_OF_TEST[2:]) + first_hash).hex()
    assert call(CHECK, "done(bytes32)", run_id) == "0x" + "00" * 31 + "01", "every segment ran"
    batches = [(read(f"settle/batch{i}.bin"), read(f"settle/rows{i}.bin")) for i in range(meta["batches"])]
    settle_many = lambda i, j: calldata(
        "settleMany(bytes32,uint256[],bytes[],bytes[])",
        ("bytes32", bytes.fromhex(run_id[2:])),
        ("uint[]", list(range(i, j))),
        ("bytes[]", [b for b, _ in batches[i:j]]),
        ("bytes[]", [r for _, r in batches[i:j]]),
    )
    i = 0
    while i < len(batches):
        # As many batches as one call of at most CALL_BYTES of data takes, measured on the call itself.
        j = i + 1
        while j < len(batches) and (len(settle_many(i, j + 1)) - 2) // 2 <= CALL_BYTES:
            j += 1
        data = settle_many(i, j)
        receipt = send(SETTLE, data)
        gas.append(mined_ok(receipt, f"batches {i} to {j - 1}, {(len(data) - 2) // 2} bytes"))
        i = j
    public = read("public.bin")
    receipt = send(SETTLE, calldata("prove(bytes,bytes)", ("bytes", public[:216]), ("bytes", public[216:280])))
    gas.append(mined_ok(receipt, "prove"))
    statement = "0x" + open(f"{folder}/statement.bin", "rb").read().hex()
    assert call(SETTLE, "isVerified(bytes32)", statement) == "0x" + "00" * 31 + "01", "the statement is proven"
    print(f"    proven in {proven - begin:.0f} s, verified in {len(gas)} transactions, {sum(gas):,} gas, the largest {max(gas):,}")
    return statement


class Vault:
    def __init__(self, index):
        self.index = index
        self.key, self.slot, self.hash, self.second = run(VAULT, "identity", str(index)).split("\n")
        self.address = "0x" + call(FACTORY, "predictVault(bytes,uint256)", self.hash, 0)[-40:]
        self.nonces = 0

    def op(self, call_data, header=None, policy_key="0x" + "00" * 32, init=False):
        nonce = int(KEY, 16) << 96 | self.nonces
        limits = f"0x{3_000_000:032x}{2_000_000:032x}"
        code = FACTORY + encoded("createVault(bytes,uint256)", self.hash, 0)[2:] if init else "0x"
        signature = run(CAST, "abi-encode", "f(bytes,bytes32)", header or "0x", policy_key)
        fields = (self.address, nonce, code, call_data, limits, 100_000, f"0x{10**9:032x}{10**9:032x}", "0x", signature)
        return "(" + ",".join(map(str, fields)) + ")"

    def hash_of(self, op):
        return call(ENTRY, f"getUserOpHash({USER_OP})", op)


def handle(vault, op):
    """Whether the EntryPoint ran the operation, and the reason if not."""
    data = encoded(f"handleOps({USER_OP}[],address)", f"[{op}]", FACTORY_OF_TEST)
    try:
        rpc("eth_call", {"from": FACTORY_OF_TEST, "to": ENTRY, "data": data, "gas": hex(TX_GAS)}, "latest")
    except RuntimeError as error:
        # FailedOp(uint256,string), whose text starts with the EntryPoint's own code.
        code = re.search("4141(3[0-9]3[0-9])", str(error))
        return False, "AA" + bytes.fromhex(code[1]).decode() if code else str(error)[:300]
    receipt = send(ENTRY, data)
    event = "0x" + hash256(b"UserOperationEvent(bytes32,address,address,uint256,bool,uint256,uint256)").hex()
    log = next(l for l in receipt["logs"] if l["topics"][0] == event)
    success = int(log["data"][66:130], 16) == 1
    vault.nonces += 1
    print(f"    ran in {int(receipt['gasUsed'], 16)} gas")
    return success, None


def execute(target, value, data="0x"):
    return encoded("execute(bytes32,bytes)", "0x" + "00" * 32, target.lower() + f"{value:064x}" + data[2:])


def balance(address):
    return int(rpc("eth_getBalance", address, "latest"), 16)


def mined():
    """A new block: its header, its timestamp and the user's entry under its root, all in the past once another follows."""
    rpc("evm_mine")
    number = int(rpc("eth_blockNumber"), 16)
    state = state_of(number, one.slot)
    header, block = header_of(number)
    rpc("evm_mine")
    return header, int(block["timestamp"], 16), state


CODES = json.load(open(f"{HERE}/test/fixtures/codes.json"))
ENTRY = CODES["entryPoint"]["address"]
node = subprocess.Popen([shutil.which("anvil") or "anvil", "--port", "8599", "--chain-id", "4663", "--silent", "--hardfork", "cancun", "--gas-limit", str(TX_GAS)])
try:
    for _ in range(100):
        try:
            rpc("eth_chainId")
            break
        except OSError:
            time.sleep(0.1)
    for contract in CODES.values():
        rpc("anvil_setCode", contract["address"], contract["code"])
    rpc("anvil_setCode", ARB_SYS, "0x435f5260205ff3")
    print("0. the verifier, from the key's code")
    CHECK, SETTLE, DEPLOYMENT = deploy_verifier()
    # The program names the store's address, so its code goes there.
    # The store's constructor runs at its address, as it checks.
    rpc("anvil_setCode", STORE, creation("PolicyStore", SETTLE))
    rpc("anvil_setCode", STORE, rpc("eth_call", {"to": STORE}, "latest"))
    KEY = deploy("MortisePolicyKey", STORE)
    FACTORY = deploy("MortiseFactory", deploy("MortisePolicySetup", KEY))
    one, two = Vault(0), Vault(1)
    assert one.key == two.key and one.hash != two.hash and one.address != two.address
    for vault in (one, two):
        rpc("anvil_setBalance", vault.address, hex(10**18))
    paid = lambda n: "0x" + f"{0xFA11 + n:040x}"

    print("1. a first spend from a vault that does not exist yet, under the first policy")
    data = execute(paid(1), 10**17)
    draft = one.op(data, init=True)
    header, _, state = mined()
    op = one.op(data, header, init=True)
    assert one.hash_of(op) == one.hash_of(draft), "the signature is not in the hash"
    assert handle(one, op) == (False, "AA24"), "nothing is proven yet"
    verify("spend", 0, one.address, one.hash_of(op), state)
    wrong = one.op(execute(paid(1), 2 * 10**17), header, init=True)
    assert handle(one, wrong) == (False, "AA24"), "another amount"
    assert handle(one, one.op(data, header, one.key, init=True)) == (False, "AA24"), "the escape hatch is another statement"
    late, mid = mined()[0], len(header) - 2
    assert handle(one, one.op(data, late, init=True)) == (False, "AA24"), "another block's root"
    assert handle(one, one.op(data, header[:mid] + "ff", init=True)) == (False, "AA24"), "no block's header"
    assert handle(one, op) == (True, None) and balance(paid(1)) == 10**17
    assert call(KEY, "policyHashOf(address)", one.address) == one.hash
    again = one.op(data, header).replace(f",{int(KEY, 16) << 96 | 1},", f",{int(KEY, 16) << 96},", 1)
    assert handle(one, again) == (False, "AA25"), "an approval serves once"

    print("2. the policy is replaced at its key")
    assert call(STORE, "policyCommitments(bytes32)", one.key) == "0x" + "00" * 32
    refused = lambda commitment: subprocess.run([CAST, "call", "--rpc-url", URL, STORE, "set(bytes32,bytes32)", one.key, commitment], capture_output=True).returncode != 0
    assert refused(one.second)
    statement = verify("update", 0, mined()[2])
    assert call(STORE, "updateStatement(bytes32,bytes32)", one.key, one.second) == statement
    assert refused(one.key) and refused("0x" + "00" * 32)
    before = mined()
    receipt = send(STORE, encoded("set(bytes32,bytes32)", one.key, one.second))
    assert receipt["status"] == "0x1" and call(STORE, "policyCommitments(bytes32)", one.key) == one.second
    print(f"    set in {int(receipt['gasUsed'], 16)} gas")
    assert refused(one.second), "the same approval again"
    assert int(call(STORE, "nonces(bytes32)", one.key), 16) == 1
    slot = "0x" + hash256(bytes.fromhex(one.key[2:]) + bytes(32)).hex()
    assert slot == one.slot and rpc("eth_getStorageAt", STORE, slot, "latest") == one.second

    print("3. another vault of the same user, untouched, obeys the second policy")
    data = execute(paid(2), 3 * 10**17)
    header, _, state = mined()
    op = two.op(data, header, init=True)
    verify("spend", 1, two.address, two.hash_of(op), state)
    assert handle(two, op) == (True, None) and balance(paid(2)) == 3 * 10**17

    print("4. the first policy spends under a root from before its end, and no longer once that root is old")
    header, timestamp, state = before
    data = execute(paid(3), 10**16)
    op = one.op(data, header)
    verify("spend", 0, one.address, one.hash_of(op), state)
    kept = rpc("evm_snapshot")
    assert handle(one, op) == (True, None) and balance(paid(3)) == 10**16, "the draft's window"
    rpc("evm_revert", kept)
    one.nonces -= 1
    kept = rpc("evm_snapshot")
    rpc("evm_setNextBlockTimestamp", hex(timestamp + 768))
    mined()
    assert handle(one, op) == (True, None), "at 64 slots"
    rpc("evm_revert", kept)
    one.nonces -= 1
    rpc("evm_setNextBlockTimestamp", hex(timestamp + 769))
    mined()
    assert handle(one, op) == (False, "AA22"), "past 64 slots"

    print("5. the escape hatch: the key in the clear, and the store's entry as it is now")
    data = execute(paid(4), 10**16)
    header, _, state = mined()
    op = one.op(data, header, one.key)
    verify("clear", 0, one.address, one.hash_of(op), state)
    assert handle(one, one.op(data, header)) == (False, "AA24"), "it is no proof of a branch"
    assert handle(one, op) == (True, None) and balance(paid(4)) == 10**16
    print("every step as the draft says")
finally:
    node.terminate()
