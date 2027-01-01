## Severity rubric

For each confirmed claim, answer from the code first:

1. **Effect:** what goes wrong, and can it be undone?
2. **Condition:** what must happen for it? Name every condition.
3. **Stated or handled:** does the change, its docs or other code already state it as a choice, or deal with it?

Then take the first level that fits:

| Level | When |
|---|---|
| (left out) | The code refutes it, or other code already prevents it |
| `info` | A choice the change states, or nothing can reach it today, or it needs two or more independent unlikely conditions |
| `minor` | It needs one unlikely condition, or its effect is small or easily undone |
| `critical` | Ordinary use or an outsider can cause it, and it loses data, exposes a credential, or gets past a permission or trust boundary |
| `major` | Ordinary use reaches it, and the result is wrong or breaks a requirement the change states |

An outsider who can trigger a condition at will makes it a likely one. Where data loss or a security effect
cannot be undone, one unlikely condition gives `major`, not `minor`.

Weigh the claims together:

- The same defect from two readers is one finding. Agreement does not raise its level.
- Many small findings do not add up to a larger one. But if two claims together make one defect, report that
  defect and rate its combined effect.
