## Findings first raised by an advisory reader

A finding in an earlier tier's verdict may have the field `adopted_from`. It names the
advisory reader, a model of another family, that raised it before the reviewer
confirmed it.

- Keep the field, unchanged, on every finding you keep or merge. Never add it yourself.
- It changes nothing else: not the severity, not the risk, not the decision.
- If you write a `body`, end that finding there with `{{first-raised-by:<name>}}`, with
  the field's value as `<name>`. It becomes the credit.
