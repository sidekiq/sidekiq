# frozen_string_literal: true

module Sidekiq
  module Paginator
    TYPE_CACHE = {
      "dead" => "zset",
      "retry" => "zset",
      "schedule" => "zset"
    }

    def page(key, pageidx = 1, page_size = 25, opts = nil)
      current_page = (pageidx.to_i < 1) ? 1 : pageidx.to_i
      # A negative page_size makes the Redis range end negative, which Redis
      # interprets as an offset from the end, returning almost the whole set
      # instead of an empty page (same guard as page_items below).
      page_size = 0 if page_size < 0
      pageidx = current_page - 1
      total_size = 0
      items = []
      starting = pageidx * page_size
      ending = starting + page_size - 1
      # A zero page size would compute ending as -1, which Redis reads as
      # "to the end"; use an empty range instead.
      starting, ending = 1, 0 if page_size == 0

      Sidekiq.redis do |conn|
        # horrible, think you can make this cleaner?
        type = TYPE_CACHE[key]
        if type
        elsif key.start_with?("queue:")
          type = TYPE_CACHE[key] = "list"
        else
          type = conn.type(key)
          TYPE_CACHE[key] = type unless type == "none"
        end
        rev = opts && opts[:reverse]

        case type
        when "zset"
          total_size, items = conn.multi { |transaction|
            transaction.zcard(key)
            if rev
              transaction.zrange(key, starting, ending, "REV", "withscores")
            else
              transaction.zrange(key, starting, ending, "withscores")
            end
          }
          [current_page, total_size, items]
        when "list"
          total_size, items = conn.multi { |transaction|
            transaction.llen(key)
            if rev
              transaction.lrange(key, -ending - 1, -starting - 1)
            else
              transaction.lrange(key, starting, ending)
            end
          }
          items.reverse! if rev
          [current_page, total_size, items]
        when "none"
          [1, 0, []]
        else
          raise "can't page a #{type}"
        end
      end
    end

    def page_items(items, pageidx = 1, page_size = 25)
      current_page = (pageidx.to_i < 1) ? 1 : pageidx.to_i
      # A negative page_size makes Array#[] return nil instead of a slice, which
      # would crash callers iterating the result (e.g. the Web UI Busy page).
      page_size = 0 if page_size < 0
      pageidx = current_page - 1
      starting = pageidx * page_size
      items = items.to_a
      total_size = items.size
      if starting > total_size
        starting = 0
        current_page = 1
      end
      [current_page, total_size, items[starting, page_size]]
    end
  end
end
