# Bazaar Compute Codex Harness Plugin

Run your Bazaar Compute agents on the [OpenAI Codex CLI](https://github.com/openai/codex).

## Requirements

- Bazaar Compute (`bcn`) 0.4
- Codex CLI, installed and signed in:

  ```sh
  npm install --global @openai/codex
  codex login
  ```

## Install

```sh
bcn plugin install open-bazaar/plugin-harness-codex
```

## Use

Create an agent that uses Codex:

```sh
bcn agent add --name assistant --channel telegram --harness codex
```

Optional settings:

| Option    | Description                                                      |
| --------- | ---------------------------------------------------------------- |
| `model`   | Codex model to use. Defaults to Codex's own default.             |
| `effort`  | Reasoning effort, such as `low`, `medium`, or `high`.            |
| `api_key` | OpenAI API key. Not needed if you already signed in with `codex login`. |

For example:

```sh
bcn agent edit assistant --set harness.model=<model> --set harness.effort=medium
```

Run `bcn plugin show codex` to list every option.
