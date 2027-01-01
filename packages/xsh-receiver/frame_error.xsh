##! Public STB2 diagnostics shared by the decoder and its group readers.

## Protocol rejections safe to return to the submitting host.
export error FrameError = InvalidFrame(message: Str) | UnknownVersion(message: Str) | InvalidBatch(message: Str)
