# 11-28 の一巡の前後で HeirloomReactive（Lasna）と vault（Sepolia）の残高を比べる（CRON の空振りの分も含めた実際の減り）。
# 使い方: python tools/run_balance.py
import json, pathlib, urllib.request

import os
RPC = {"sepolia": os.environ.get("SEPOLIA_RPC", "https://ethereum-sepolia-rpc.publicnode.com"), "lasna": "https://lasna-rpc.rnk.dev/"}
here = pathlib.Path(__file__).resolve().parent.parent
ev = json.loads((here / "evidence" / "run-20261128T102528Z.json").read_text(encoding="utf-8"))
A = {"lasna": "0x7Aea6C995BA3D371438A6927CA89d596DA2C6BdF", "sepolia": "0x5244b6F267B657FE25A8352d2E1b3Aa3ba721b47"}


def rpc(chain, method, params):
    req = urllib.request.Request(RPC[chain], data=json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode(), headers={"content-type": "application/json", "user-agent": "heirloom-check"})
    j = json.load(urllib.request.urlopen(req, timeout=30))
    if "error" in j:
        raise RuntimeError(j["error"])
    return j["result"]


def blk(chain, h):
    return int(rpc(chain, "eth_getTransactionReceipt", [h])["blockNumber"], 16)


for chain, first, last in (("lasna", ev["reactive"]["track_on_WillCreated"], ev["reactive"]["drop_on_Released"]), ("sepolia", ev["origin"]["createWill"], ev["callbacks"]["release"])):
    b0, b1 = blk(chain, first) - 1, blk(chain, last) + 1
    try:
        v0 = int(rpc(chain, "eth_getBalance", [A[chain], hex(b0)]), 16)
        v1 = int(rpc(chain, "eth_getBalance", [A[chain], hex(b1)]), 16)
        print(f"{chain}: block {b0} → {b1}: {v0 / 1e18:.6f} → {v1 / 1e18:.6f}（差 {(v0 - v1) / 1e18:.6f}）")
    except Exception as e:
        print(chain, "履歴の残高が取れない", str(e)[:200])
