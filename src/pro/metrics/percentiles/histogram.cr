require "json"

module JoobQPro
  module Percentiles
    # Histogram for tracking value distributions and calculating percentiles.
    #
    # Uses a bucketed approach for memory efficiency while maintaining
    # accuracy for percentile calculations (p50, p95, p99).
    #
    # Example:
    # ```
    # histogram = Histogram.new("job_wait_time", buckets: Histogram::LATENCY_BUCKETS)
    # histogram.observe(0.005) # 5ms
    # histogram.observe(0.150) # 150ms
    # histogram.observe(2.5)   # 2.5s
    #
    # puts histogram.percentile(50) # p50
    # puts histogram.percentile(95) # p95
    # puts histogram.percentile(99) # p99
    # ```
    class Histogram
      include JSON::Serializable

      # Pre-defined bucket boundaries for latency tracking (in seconds)
      # Covers 1ms to 60s with logarithmic distribution
      LATENCY_BUCKETS = [
        0.001, 0.005, 0.010, 0.025, 0.050, 0.100, # 1ms - 100ms
        0.250, 0.500, 1.0, 2.5, 5.0, 10.0,        # 250ms - 10s
        30.0, 60.0,                               # 30s - 60s
      ]

      # Pre-defined bucket boundaries for throughput tracking (jobs/second)
      THROUGHPUT_BUCKETS = [
        1.0, 5.0, 10.0, 25.0, 50.0, 100.0,
        250.0, 500.0, 1000.0, 2500.0, 5000.0, 10000.0,
      ]

      getter name : String
      getter buckets : Array(Float64)
      getter counts : Array(Int64)
      getter sum : Float64
      getter count : Int64
      getter min : Float64
      getter max : Float64
      getter last_reset : Time

      def initialize(
        @name : String,
        buckets : Array(Float64) = LATENCY_BUCKETS,
        counts : Array(Int64)? = nil,
        @sum : Float64 = 0.0,
        @count : Int64 = 0,
        @min : Float64 = Float64::MAX,
        @max : Float64 = 0.0,
        @last_reset : Time = Time.utc,
      )
        @buckets = buckets
        # Initialize counts array (one per bucket + overflow bucket)
        @counts = counts || Array(Int64).new(@buckets.size + 1, 0_i64)
      end

      # Record a value in the histogram
      def observe(value : Float64)
        # Find the appropriate bucket
        bucket_index = find_bucket(value)
        @counts[bucket_index] += 1
        @count += 1
        @sum += value
        @min = value if value < @min
        @max = value if value > @max
      end

      # Observe multiple values at once
      def observe_batch(values : Array(Float64))
        values.each { |v| observe(v) }
      end

      # Calculate a percentile (0-100)
      def percentile(p : Int32 | Float64) : Float64
        return 0.0 if @count == 0

        target = (@count * p / 100.0).ceil.to_i64
        cumulative = 0_i64

        @counts.each_with_index do |count, i|
          cumulative += count
          if cumulative >= target
            # Return the upper bound of this bucket
            return bucket_upper_bound(i)
          end
        end

        @max # Fallback to max if not found
      end

      # Get p50 (median)
      def p50 : Float64
        percentile(50)
      end

      # Get p95
      def p95 : Float64
        percentile(95)
      end

      # Get p99
      def p99 : Float64
        percentile(99)
      end

      # Get average (mean)
      def mean : Float64
        return 0.0 if @count == 0
        @sum / @count
      end

      # Get all standard percentiles at once
      def percentiles : PercentileStats
        PercentileStats.new(
          p50: p50,
          p95: p95,
          p99: p99,
          mean: mean,
          min: @count > 0 ? @min : 0.0,
          max: @max,
          count: @count
        )
      end

      # Reset the histogram
      def reset
        @counts = Array(Int64).new(@buckets.size + 1, 0_i64)
        @sum = 0.0
        @count = 0
        @min = Float64::MAX
        @max = 0.0
        @last_reset = Time.utc
      end

      # Merge another histogram into this one (for distributed aggregation)
      def merge(other : Histogram)
        raise "Cannot merge histograms with different buckets" unless @buckets == other.buckets

        other.counts.each_with_index do |count, i|
          @counts[i] += count
        end
        @sum += other.sum
        @count += other.count
        @min = other.min if other.min < @min
        @max = other.max if other.max > @max
      end

      # Get bucket distribution as percentages
      def distribution : Array(BucketInfo)
        total = @count.to_f64
        return [] of BucketInfo if total == 0

        result = [] of BucketInfo
        @buckets.each_with_index do |upper, i|
          lower = i == 0 ? 0.0 : @buckets[i - 1]
          pct = (@counts[i] / total) * 100
          result << BucketInfo.new(
            lower: lower,
            upper: upper,
            count: @counts[i],
            percentage: pct
          )
        end

        # Add overflow bucket
        if @counts.last > 0
          result << BucketInfo.new(
            lower: @buckets.last,
            upper: Float64::INFINITY,
            count: @counts.last,
            percentage: (@counts.last / total) * 100
          )
        end

        result
      end

      private def find_bucket(value : Float64) : Int32
        @buckets.each_with_index do |upper, i|
          return i if value <= upper
        end
        @buckets.size # Overflow bucket
      end

      private def bucket_upper_bound(index : Int32) : Float64
        return @buckets[index] if index < @buckets.size
        @max # Overflow bucket uses max observed value
      end
    end

    # Statistics from percentile calculations
    struct PercentileStats
      include JSON::Serializable

      getter p50 : Float64
      getter p95 : Float64
      getter p99 : Float64
      getter mean : Float64
      getter min : Float64
      getter max : Float64
      getter count : Int64

      def initialize(
        @p50 : Float64,
        @p95 : Float64,
        @p99 : Float64,
        @mean : Float64,
        @min : Float64,
        @max : Float64,
        @count : Int64,
      )
      end

      # Format for display
      def to_display_hash : Hash(String, String)
        {
          "p50"   => format_duration(@p50),
          "p95"   => format_duration(@p95),
          "p99"   => format_duration(@p99),
          "mean"  => format_duration(@mean),
          "min"   => format_duration(@min),
          "max"   => format_duration(@max),
          "count" => @count.to_s,
        }
      end

      private def format_duration(seconds : Float64) : String
        if seconds < 0.001
          "#{(seconds * 1_000_000).round(2)}µs"
        elsif seconds < 1.0
          "#{(seconds * 1000).round(2)}ms"
        else
          "#{seconds.round(3)}s"
        end
      end
    end

    # Information about a single histogram bucket
    struct BucketInfo
      include JSON::Serializable

      getter lower : Float64
      getter upper : Float64
      getter count : Int64
      getter percentage : Float64

      def initialize(@lower, @upper, @count, @percentage)
      end
    end
  end
end
