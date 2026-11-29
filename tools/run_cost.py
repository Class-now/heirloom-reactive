# 11-28 の一巡で、Sepolia のコールバックと Lasna の react tx にかかった手数料を receipt から足す。
# 使い方: python tools/run_cost.py（evidence/run-20261128T102528Z.json を読む）
import json, pathlib, urllib.request

RPC = {"sepolia": "https://ethereum-sepolia-rpc.publicnode.com", "lasna": "https://lasna-rpc.rnk.dev/"}
here = pathlib.Path(__file__).resolve().parent.parent
ev = json.loads((here / "evidence" / "run-20261128T102528Z.json").read_text(encoding="utf-8"))


def rpc(chain, method, params):
    req = urllib.request.Request(RPC[chain], data=json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode(), headers={"content-type": "application/json", "user-agent": "heirloom-check"})
    return json.load(urllib.request.urlopen(req, timeout=30))["result"]


tot = {"sepolia": 0, "lasna": 0}
for chain, txs in (("sepolia", ev["callbacks"]), ("lasna", {k: v for k, v in ev["reactive"].items() if isinstance(v, str) and v.startswith("0x") and len(v) == 66})):
    for k, h in txs.items():
        r = rpc(chain, "eth_getTransactionReceipt", [h])
        gp = r.get("effectiveGasPrice") or rpc(chain, "eth_getTransactionByHash", [h]).get("gasPrice") or "0x0"
        fee = int(r["gasUsed"], 16) * int(gp, 16)
        tot[chain] += fee
        print(f"{chain:8} {k:22} gas {int(r['gasUsed'], 16):>8} price {int(gp, 16) / 1e9:.6f} gwei fee {fee / 1e18:.8f}")
print({k: v / 1e18 for k, v in tot.items()})
for name, chain, addr in (("vault", "sepolia", "0x5244b6F267B657FE25A8352d2E1b3Aa3ba721b47"), ("reactive", "lasna", "0x7Aea6C995BA3D371438A6927CA89d596DA2C6BdF"), ("deployer-sep", "sepolia", "0xee1F62eD8DdD1E22DFe647CFbA93BdD3C820ea10"), ("deployer-lasna", "lasna", "0xee1F62eD8DdD1E22DFe647CFbA93BdD3C820ea10"), ("owner-sep", "sepolia", "0x70D9F19484C9d1b15cBC9e941945Ae0bb7071D98")):
    print(name, int(rpc(chain, "eth_getBalance", [addr, "latest"]), 16) / 1e18)
