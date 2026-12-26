# Editing published history

Rewriting commits or tags that others may already have.
Other people see each step at once, and none of them can be taken back.

| Before the push | Why |
|---|---|
| Run the whole sequence against a throwaway remote. | A step that fails half way leaves the real one between two histories. |
| List the tags the remote holds. | A local tag it does not have publishes its whole old history with the next push of tags. |
| List the open pull requests, and move each wanted one to an issue with a notice. | A forced push that rewrites the base branch closes them all in the same second. |
| Count the releases, pull requests, issues and people the edit touches. | Nobody who watches the repo gets a message: no release published again, no pull request closed, no person mentioned again by a rewritten commit. |
