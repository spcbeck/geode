require "wait_group"

module Geode
  module Engine
    # Bounded multi-core worker pool helper for parallel asset cooking, checking, and inspection.
    module Parallel
      {% unless flag?(:without_mt) %}
        @@pool : Fiber::ExecutionContext::Parallel? = nil
        @@pool_mutex = Sync::Mutex.new

        def self.acquire_pool(worker_count : Int32) : Fiber::ExecutionContext::Parallel
          @@pool_mutex.synchronize do
            if pool = @@pool
              pool.resize(worker_count) if pool.capacity < worker_count
              pool
            else
              Fiber::ExecutionContext::Parallel.new("geode-workers", maximum: worker_count).tap do |pool|
                @@pool = pool
              end
            end
          end
        end
      {% end %}

      # Maps `items` across up to `jobs` parallel workers (`-Dwithout_mt` disables multi-threading).
      def self.map(items : Array(T), jobs : Int32, &block : T -> U) : Array(U) forall T, U
        return [] of U if items.empty?

        worker_count = Math.max(1, Math.min(jobs, items.size))

        {% unless flag?(:without_mt) %}
          if worker_count > 1
            results = Array(U?).new(items.size, nil)
            errors = Array(Exception?).new(items.size, nil)
            pool = acquire_pool(worker_count)
            next_idx = Atomic(Int32).new(0)
            wg = WaitGroup.new(worker_count)

            worker_count.times do
              pool.spawn do
                begin
                  loop do
                    pos = next_idx.add(1)
                    break if pos >= items.size
                    begin
                      results[pos] = block.call(items[pos])
                    rescue ex : Exception
                      errors[pos] = ex
                    end
                  end
                ensure
                  wg.done
                end
              end
            end

            wg.wait
            errors.each { |err| raise err if err }
            return results.map(&.as(U))
          end
        {% end %}

        items.map { |item| block.call(item) }
      end
    end
  end
end
