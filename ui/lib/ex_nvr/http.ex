defmodule ExNVR.HTTP do
  @moduledoc false

  @spec get(binary(), Keyword.t()) ::
          {:ok, Req.Response.t()} | {:error, Exception.t()}
  def get(url, opts \\ []) do
    call(:get, url, nil, opts)
  end

  @spec post(binary(), any(), Keyword.t()) ::
          {:ok, Req.Response.t()} | {:error, Exception.t()}
  def post(url, body, opts \\ []) do
    call(:post, url, body, opts)
  end

  @doc """
  Stream the response body of a GET request directly into `dest`.
  """
  @spec download(binary(), Path.t(), Keyword.t()) ::
          {:ok, Req.Response.t()} | {:error, Exception.t()}
  def download(url, dest, opts \\ []) do
    opts = Keyword.merge(opts, method: :get, url: url)

    :get
    |> build_request(opts, Req.Finch)
    |> Req.request(into: File.stream!(dest), auth: auth_from_opts(opts))
  end

  @doc """
  Upload a file as multipart form data under `field`.

  The digest challenge is fetched with an empty request first so the file is only sent once.
  """
  @spec upload(binary(), String.t(), Path.t(), Keyword.t()) ::
          {:ok, Req.Response.t()} | {:error, term()}
  def upload(url, field, path, opts \\ []) do
    boundary =
      "----ExNVRFormBoundary" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

    filename = Keyword.get(opts, :filename, Path.basename(path))

    # laid out as browsers do, Milesight rejects the form built by the Multipart library
    head =
      "--#{boundary}\r\n" <>
        ~s(Content-Disposition: form-data; name="#{field}"; filename="#{filename}"\r\n) <>
        "Content-Type: application/octet-stream\r\n\r\n"

    tail = "\r\n--#{boundary}--\r\n"

    # content length is set explicitly, cameras may not support chunked uploads
    headers = [
      {"content-length", to_string(byte_size(head) + File.stat!(path).size + byte_size(tail))},
      {"content-type", "multipart/form-data; boundary=#{boundary}"}
    ]

    with {:ok, auth_headers} <- upload_auth_headers(url, opts) do
      Req.post(url,
        headers: auth_headers ++ headers,
        body: Stream.concat([[head], File.stream!(path, 65_536), [tail]]),
        receive_timeout: Keyword.get(opts, :timeout, to_timeout(minute: 10)),
        retry: false,
        decode_body: false
      )
    end
  end

  defp upload_auth_headers(url, opts) do
    # cameras label replies as JSON that are not, e.g. Milesight `{errcode:-1}`
    case Req.get(url, retry: false, decode_body: false) do
      {:ok, %Req.Response{status: 401} = response} ->
        digest_challenge =
          response
          |> Req.Response.get_header("www-authenticate")
          |> Enum.find_value(fn
            "Digest " <> challenge -> challenge
            _other -> nil
          end)

        {:ok, upload_auth_header(digest_challenge, url, opts)}

      {:ok, _response} ->
        {:ok, []}

      error ->
        error
    end
  end

  defp upload_auth_header(nil, _url, opts) do
    case auth_from_opts(opts) do
      {:basic, credentials} -> [{"Authorization", "Basic " <> Base.encode64(credentials)}]
      _other -> []
    end
  end

  defp upload_auth_header(digest_challenge, url, opts) do
    digest =
      digest_challenge
      |> build_digest_auth_opts(:post, URI.parse(url), opts[:username], opts[:password])
      |> encode_digest()

    [{"Authorization", digest}]
  end

  defp call(method, url, body, opts) do
    opts = Keyword.merge(opts, method: method, url: url)
    do_call(method, body, opts)
  end

  defp do_call(method, body, opts) when is_map(body) do
    build_request(method, opts) |> Req.request(json: body, auth: auth_from_opts(opts))
  end

  defp do_call(method, body, opts) do
    build_request(method, opts) |> Req.request(body: body, auth: auth_from_opts(opts))
  end

  defp build_request(method, opts, adapter \\ __MODULE__.HTTPoisonAdapter) do
    Req.Request.new(method: method, url: opts[:url], adapter: adapter)
    |> Req.Steps.attach()
    |> Req.Request.prepend_response_steps(
      digest_auth: fn params -> digest_auth(params, {opts[:username], opts[:password]}) end
    )
  end

  defp auth_from_opts(opts) do
    case opts[:auth_type] do
      :bearer -> {:bearer, opts[:token]}
      :basic -> {:basic, "#{opts[:username]}:#{opts[:password]}"}
      _other -> nil
    end
  end

  # Digest auth step for Req
  defp digest_auth({request, %{status: 401} = response}, {username, password}) do
    with ["Digest " <> digest | _] <- Req.Response.get_header(response, "www-authenticate"),
         true <- not is_nil(username) and not is_nil(password),
         false <- match?("Digest " <> _, Req.Request.get_option(request, :auth)) do
      digest =
        digest
        |> build_digest_auth_opts(request.method, request.url, username, password)
        |> encode_digest()

      # run_request/1 re-runs the auth step, so the header must go through the :auth option
      request
      |> Req.Request.put_option(:auth, digest)
      |> Req.Request.run_request()
    else
      _other -> {request, response}
    end
  end

  defp digest_auth({request, response}, _credentials), do: {request, response}

  defp build_digest_auth_opts(digest, method, url, username, password) do
    %{
      nonce: match_pattern("nonce", digest),
      realm: match_pattern("realm", digest),
      qop: match_pattern("qop", digest),
      username: username,
      password: password,
      method: Atom.to_string(method) |> String.upcase(),
      path: url.path
    }
  end

  defp encode_digest(opts) do
    ha1 = md5([opts.username, opts.realm, opts.password])
    ha2 = md5([opts.method, opts.path])
    nonce_count = "00000001"
    client_nonce = :crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)
    response = digest_response_attribute(ha1, ha2, opts, nonce_count, client_nonce)

    digest_token =
      %{
        "username" => opts.username,
        "realm" => opts.realm,
        "nonce" => opts.nonce,
        "uri" => opts.path,
        "response" => response,
        "qop" => opts.qop,
        "cnonce" => client_nonce,
        "nc" => nonce_count
      }
      |> Map.filter(fn {_key, value} -> value != nil end)
      |> Enum.map_join(", ", fn {key, value} -> ~s(#{key}="#{value}") end)

    "Digest " <> digest_token
  end

  defp match_pattern(pattern, digest) do
    case Regex.run(~r/#{pattern}=\"(?<value>.*)\"/U, digest) do
      [_match, value] -> value
      _other -> nil
    end
  end

  defp digest_response_attribute(ha1, ha2, %{qop: nil} = opts, _nonce_count, _client_nonce) do
    md5([ha1, opts.nonce, ha2])
  end

  defp digest_response_attribute(ha1, ha2, opts, nonce_count, client_nonce) do
    md5([ha1, opts.nonce, nonce_count, client_nonce, opts.qop, ha2])
  end

  defp md5(value) do
    value
    |> Enum.join(":")
    |> IO.iodata_to_binary()
    |> :erlang.md5()
    |> Base.encode16(case: :lower)
  end

  defmodule HTTPoisonAdapter do
    @moduledoc false

    @spec run(Req.Request.t()) :: {Req.Request.t(), Req.Response.t() | Exception.t()}
    def run(req) do
      case HTTPoison.request(req.method, URI.to_string(req.url), req.body || "", req.headers) do
        {:ok, resp} ->
          {req,
           %Req.Response{
             status: resp.status_code,
             headers: headers_to_map(resp.headers),
             body: resp.body
           }}

        {:error, reason} ->
          {req, reason}
      end
    end

    defp headers_to_map(headers) do
      Enum.reduce(headers, %{}, fn {key, value}, acc ->
        key = String.downcase(key, :ascii)
        Map.update(acc, key, [value], &(&1 ++ [value]))
      end)
    end
  end
end
