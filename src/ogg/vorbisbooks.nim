## Derived from libvorbis, copyright (c) 2002-2020 Xiph.org Foundation.
## Redistribution terms are in licenses/vorbis.txt.
## Vorbis I packed codebooks and vector lookup.
import std/[bitops, math]
import profiles
import bitstreams

type Book* = object
  dimension*, entries*, lookup*: int
  nodes: seq[array[2, int32]]
  minimum, delta: float32
  steps: seq[uint16]
  cumulative: bool

proc unpackFloat(r: var BitReader): float32 =
  ## Decodes the Vorbis signed mantissa and biased binary exponent.
  let value = r.readUnsigned(32)
  let exponent = clamp(int((value shr 21) and 1023) - 788, -63, 63)
  result = float32(float64(value and 0x1fffff) * pow(2.0, float64(exponent)))
  if (value shr 31) != 0:
    result = -result

proc quantCount(entries, dimension: int): int =
  ## Finds the largest integer whose dimension-th power fits in entries.
  var lo = 1
  var hi = entries
  while lo < hi:
    let mid = (lo + hi + 1) div 2
    var product = 1
    for i in 0 ..< dimension:
      if product > entries div mid:
        product = entries + 1
        break
      product *= mid
    if product <= entries: lo = mid
    else: hi = mid - 1
  lo

proc readBook*(r: var BitReader, budget: var int): Book {.measure.} =
  ## Builds the prefix tree in Vorbis entry order and retains packed vectors.
  if r.read(24) != 0x564342:
    invalid("Invalid Vorbis codebook sync.")
  result.dimension = r.read(16)
  result.entries = r.read(24)
  if result.entries < 1 or result.dimension < 1 or result.entries > budget:
    invalid("Invalid or oversized Vorbis codebook.")
  budget -= result.entries
  let ordered = r.flag()
  let sparse = not ordered and r.flag()
  var
    # At most one unused right subtree exists at each depth. The deepest
    # available prefix that fits is the next codeword in Vorbis entry order.
    freeSlots: array[33, int]
    available = 1'u64  # Bit zero represents the empty tree.
    length, left, used: int
  if not sparse:
    result.nodes = newSeqOfCap[array[2, int32]](min(result.entries, 8192))
  result.nodes.add([0'i32, 0])
  if ordered:
    length = r.read(5)
  for entry in 0 ..< result.entries:
    if ordered:
      while left == 0:
        inc length
        if length > 32:
          invalid("Invalid ordered Vorbis code lengths.")
        left = r.read(ilog(result.entries - entry))
        if left > result.entries - entry:
          invalid("Invalid Vorbis code length count.")
      dec left
    else:
      if sparse and not r.flag():
        continue
      length = r.smallField(5, false) + 1
    inc used
    let candidates = available and ((1'u64 shl (length + 1)) - 1)
    if candidates == 0: invalid("Oversubscribed Vorbis codebook.")
    var depth = fastLog2(candidates)
    available = available xor (1'u64 shl depth)
    var slot = freeSlots[depth]
    while depth < length:
      var branch = 0
      if depth > 0:
        branch = result.nodes.len
        result.nodes[slot shr 1][slot and 1] = int32(branch)
        result.nodes.add([0'i32, 0])
      inc depth
      slot = branch * 2
      freeSlots[depth] = slot + 1
      available = available or (1'u64 shl depth)
    result.nodes[slot shr 1][slot and 1] = int32(-entry - 1)
  if used != 0 and available != 0 and not (used == 1 and available == 2):
    invalid("Incomplete Vorbis codebook.")
  result.lookup = r.read(4)
  if result.lookup > 2:
    invalid("Invalid Vorbis lookup type.")
  if result.lookup != 0:
    result.minimum = r.unpackFloat()
    result.delta = r.unpackFloat()
    let bits = r.read(4) + 1
    result.cumulative = r.flag()
    let count = if result.lookup == 1:
                  int64(quantCount(result.entries, result.dimension))
                else: int64(result.entries) * int64(result.dimension)
    if count > budget:
      invalid("Oversized Vorbis vector lookup.")
    budget -= int(count)
    result.steps.setLen(int(count))
    for value in result.steps.mitems:
      value = uint16(r.read(bits))

proc scalar*(r: var BitReader, book: Book): int =
  ## Walks a codeword and returns the original entry number.
  var node = 0
  while r.hasWindow:
    let bits = r.peekByte(false)
    var used = 0
    while used < 8:
      node = int(book.nodes[node][(bits shr used) and 1])
      inc used
      if node < 0:
        r.advance(used)
        return -1 - node
      if node == 0: invalid("Invalid Vorbis codeword.")
    r.advance(8)
  while true:
    node = int(book.nodes[node][r.readBit(false)])
    if node < 0: return -1 - node
    if node == 0: invalid("Invalid Vorbis codeword.")

iterator vector*(book: Book, entry: int): float64 =
  ## Expands one selected vector without allocating a dense lookup table.
  var index = entry
  var last = 0.0'f32
  for i in 0 ..< book.dimension:
    let step = if book.lookup == 1: index mod book.steps.len
               else: entry * book.dimension + i
    let value = float32(float64(book.minimum) +
      float64(book.delta) * float64(book.steps[step]) + float64(last))
    if book.cumulative: last = value
    if book.lookup == 1: index = index div book.steps.len
    yield float64(value)
