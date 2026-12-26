defmodule PiDcBridge.Attachment do
  @moduledoc """
  Inbound attachment helpers: filename sanitization, destination layout,
  download/save via Delta Chat RPC, size checks, and pi image payloads.
  """

  require Logger

  alias PiDcBridge.DCClient

  @max_name 100

  @spec attachment?(map()) :: boolean()
  def attachment?(message) when is_map(message) do
    is_binary(message["file"]) and message["file"] != ""
  end

  def attachment?(_), do: false

  @spec sanitize_filename(term()) :: String.t()
  def sanitize_filename(raw) do
    str =
      raw
      |> to_string_or_empty()
      |> String.replace("\\", "/")
      |> Path.basename()

    cleaned =
      str
      |> String.replace(~r/[^\x20-\x7E]/u, "_")
      |> String.replace(~r/[^A-Za-z0-9._-]/, "_")
      |> String.replace(~r/_+/, "_")
      |> String.replace(~r/\.{2,}/, ".")
      |> String.trim(".")
      |> String.trim("_")

    # Re-strip leading dots after underscore trimming etc.
    cleaned = String.trim_leading(cleaned, ".")

    cap(cleaned)
    |> case do
      "" -> "attachment"
      "." -> "attachment"
      ".." -> "attachment"
      name -> name
    end
  end

  defp cap(name) when byte_size(name) <= @max_name, do: name

  defp cap(name) do
    ext = Path.extname(name)

    if ext != "" and byte_size(ext) < @max_name do
      stem = binary_part(name, 0, @max_name - byte_size(ext))
      stem |> String.trim_trailing(".") |> Kernel.<>(ext)
    else
      name |> binary_part(0, @max_name) |> String.trim_trailing(".")
    end
    |> case do
      "" -> "attachment"
      n -> n
    end
  end

  defp to_string_or_empty(nil), do: ""
  defp to_string_or_empty(value) when is_binary(value), do: value
  defp to_string_or_empty(value), do: to_string(value)

  @spec destination(map(), integer() | String.t(), integer() | String.t(), String.t()) ::
          String.t()
  def destination(config, chat_id, msg_id, safe_name) do
    dir = Path.join([to_string(config.data_dir), "attachments", "chat_#{chat_id}"])
    base = Path.join(dir, "#{msg_id}_#{safe_name}")

    dest = uniquify(base)
    expanded_dir = Path.expand(dir)
    expanded_dest = Path.expand(dest)

    unless String.starts_with?(expanded_dest, expanded_dir <> "/") do
      raise ArgumentError, "attachment destination escapes directory: #{dest}"
    end

    dest
  end

  # lstat so dangling symlinks count as taken: the RPC that writes the file
  # must never be pointed at an existing path or symlink.
  defp uniquify(path) do
    if path_taken?(path), do: find_available(path, 1), else: path
  end

  defp find_available(path, n) do
    candidate = "#{path}.#{n}"
    if path_taken?(candidate), do: find_available(path, n + 1), else: candidate
  end

  defp path_taken?(path) do
    match?({:ok, _}, File.lstat(path))
  end

  @spec store(map(), term(), term(), term(), map()) ::
          {:ok, map()} | {:error, term()}
  def store(config, dc, account_id, chat_id, message) do
    msg_id = message["id"]
    max = Map.get(config, :max_attachment_bytes) || 10 * 1024 * 1024

    declared = message["fileSize"] || message["size"]

    if is_integer(declared) and declared > max do
      {:error, {:too_large, declared, max}}
    else
      do_store(config, dc, account_id, chat_id, message, msg_id, max)
    end
  end

  defp do_store(config, dc, account_id, chat_id, message, msg_id, max) do
    raw_name =
      message["filename"] || message["fileName"] ||
        Path.basename(to_string_or_empty(message["file"]))

    safe = sanitize_filename(raw_name)
    dest = destination(config, chat_id, msg_id, safe)
    dir = Path.dirname(dest)

    try do
      File.mkdir_p!(dir)
    rescue
      error -> {:error, Exception.message(error)}
    else
      _ ->
        existed_before = path_taken?(dest)

        with {:ok, _} <- DCClient.download_full_message(dc, account_id, msg_id),
             {:ok, _} <- DCClient.save_msg_file(dc, account_id, msg_id, dest) do
          check_stored(dest, safe, message, max)
        else
          {:error, reason} ->
            unless existed_before, do: File.rm(dest)
            {:error, reason}
        end
    end
  end

  defp check_stored(dest, safe, message, max) do
    case File.lstat(dest) do
      {:ok, %File.Stat{type: :regular, size: size}} ->
        if size > max do
          File.rm(dest)
          {:error, {:too_large, size, max}}
        else
          mime = message["fileMime"] || "application/octet-stream"

          {:ok,
           %{
             path: dest,
             filename: safe,
             mime: mime,
             bytes: size,
             image?: String.starts_with?(to_string(mime), "image/")
           }}
        end

      {:ok, _other} ->
        File.rm(dest)
        {:error, :not_regular_file}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec image_content(map()) :: {:ok, map()} | {:error, term()}
  def image_content(%{path: path, mime: mime}) do
    case File.read(path) do
      {:ok, binary} ->
        {:ok, %{"type" => "image", "data" => Base.encode64(binary), "mimeType" => mime}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec append_path(String.t(), String.t()) :: String.t()
  def append_path(text, path) do
    if String.trim(text || "") == "" do
      "Attachment saved at: #{path}"
    else
      "#{text}\n\nAttachment saved at: #{path}"
    end
  end
end
