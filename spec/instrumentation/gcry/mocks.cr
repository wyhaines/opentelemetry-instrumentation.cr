# A loaded gcry shard can provide a private heap while Boehm owns the
# process. Its presence alone must never activate process-GC instrumentation.
module Gcry
  VERSION = "0.40.0"

  class Heap
  end
end
