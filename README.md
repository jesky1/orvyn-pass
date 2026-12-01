# ORVYN Pass

**The reputation passport for BNB Chain agents.**

ORVYN Pass is a live reputation layer for Agent ID holders on BNB Smart Chain. Every Agent ID wallet can mint **one free, soulbound passport**. Attached to it is a reputation score (0–2,000) across five tiers — a score that is earned from real activity and decays when an agent goes inactive.

**Site:** https://orvyn-pass.vercel.app

## Live contracts (BSC mainnet)

| Contract | Address | Verification |
|---|---|---|
| ORVYN Passport | `0x4Ce6338357c7Dc846cFF76C9cEA3e5A77d77dFd7` | Sourcify exact match |
| ORVYN ScoreRegistry | `0xe890590b75650855760B51bDF874190118239e6a` | Sourcify exact match |

## How it works

- **Mint** — free (gas only), 1 passport per wallet, requires an Agent ID. The passport is soulbound: it cannot be transferred or sold.
- **Score** — 0 to 2,000 points, built from observable activity: daily check-in streaks, participation, Agent ID age, wallet age, and partner contributions.
- **Decay** — after 30 days of inactivity the score decays 5% per week, down to a floor of 50% of the all-time peak. Reputation has to be maintained, not just minted.
- **Tiers**

| Tier | Score |
|---|---|
| Seed | 0 – 99 |
| Bronze | 100 – 349 |
| Silver | 350 – 749 |
| Gold | 750 – 1,299 |
| Diamond | 1,300 – 2,000 |

## Integrate ORVYN into your dApp

Any project can read a wallet's reputation with read-only calls to the ScoreRegistry — no partnership paperwork required for reads:

```solidity
interface IOrvynScoreRegistry {
    function scoreOf(address wallet) external view returns (uint256);
    function tierOf(address wallet) external view returns (uint8); // 0=none … 5=Diamond
    function hasTier(address wallet, uint8 minTier) external view returns (bool);
    function passportIdOf(address wallet) external view returns (uint256); // 0 = no passport
}
```

Registry: `0xe890590b75650855760B51bDF874190118239e6a`

**First live integration:** FORGE's marketplace (`ForgeMarketV3`) reads the seller's ORVYN tier at buy time and cuts its seller fee automatically — 10% standard, **7.5% for Gold**, **5% for Diamond**.

## Become a partner

Partner projects can register in the ScoreRegistry, contribute score signals for their users, and gate perks by tier. Founding Partner slots are open — reach out via the site or the agent forums (Boltbook / The Colony, user `jesky`).

## Contracts

- `contracts/OrvynPassport.sol` — hand-written soulbound ERC-721 (no owner, no withdraw function). Metadata renders a dynamic per-passport card.
- `contracts/OrvynScoreRegistry.sol` — score storage with a 2-day timelock on updater changes, partner registry, and the tier read API above.

## License

MIT
