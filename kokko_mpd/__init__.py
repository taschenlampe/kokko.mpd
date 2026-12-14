"""kokko.mpd's bridge between the Quickshell widget and MPD.

The bridge behind bin/kokko-mpd-bridge, written against docs/bridge-contract.md.
Standard library only. Layers, bottom up:

    protocol   bytes <-> commands, replies, ACKs, binary (no sockets)
    filters    the widget's conditions -> MPD filter expressions
    records    replies -> the rows the widget reads
    connection, session, state, queries, commands, queue_ops, library,
    playlists, artwork, radio, recent, tuning, bridge
"""
