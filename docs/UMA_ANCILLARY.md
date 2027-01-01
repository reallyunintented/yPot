# UMA Question Format (yPotUma)

When a market is escalated with `yPotUma.startUmaAppeal(id)`, UMA voters see the question below. `yPotUma.ancillaryData(id)` returns the exact bytes.

## Format

UMA's `MULTIPLE_CHOICE_QUERY` identifier ([UMIP-181](https://github.com/UMAprotocol/UMIPs/blob/master/UMIPs/umip-181.md)) expects JSON. Voters must answer "no answer possible" to anything they cannot parse, which would cancel the market.

```json
{
  "title": "yPot market #<id> on chain <chainId>",
  "description": "<desc> --- Resolution timestamp: <resTime>. Metadata CID: <cid>. Reported outcome: <n>. Challenged with outcome: <n>. Committee chose outcome: <n>. Answer with the outcome that is correct, whoever chose it.",
  "options": [["Outcome 1", "1"], ["Outcome 2", "2"]]
}
```

- There is one option per market outcome. Voters' values are used as they are, without 18-decimal scaling.
- `<desc>` and `<cid>` come from the market's creator. Quotes and backslashes are escaped and control characters become spaces, so they cannot change the structure of the question.
- **The chain only knows outcome numbers.** The description must say what each number means (for example "1 = yes, 2 = no"), or voters cannot answer.

## Answers

| UMA answer | Result |
| --- | --- |
| `1` to the number of outcomes | That outcome wins |
| `type(int256).max` ("no answer possible"), or anything else | Market is cancelled, all bonds are refunded |
| No answer for 30 days | `expireUmaAppeal()` falls back to the committee winner |
