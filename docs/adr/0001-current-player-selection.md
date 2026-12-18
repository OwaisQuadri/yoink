# Choose the video from the current player state

Yoink checks sources as playback starts but uses the current player state to choose what to save. A server can respond to a check for a preview before the player switches to the episode. That response cannot tell Yoink which captions belong to the episode or whether the same access method still works.

A source check expires when access to that source changes. The same address can then return the full episode instead of a preview. Yoink discards the entire result and checks the source again with the new access.

A site can change access on every request. To avoid an endless loop, Yoink allows one recheck per source in each server attempt. If access changes again, Yoink tries another source for the same episode or reports failure.
