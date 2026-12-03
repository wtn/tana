require "tana/response"

class StreamTransport < Tana::Transport
  def send_head(status, fields, end_stream)
    puts status
    puts fields["content-type"]
  end

  def send_data(bytes, end_stream)
    puts bytes
    puts "end" if end_stream
  end
end
