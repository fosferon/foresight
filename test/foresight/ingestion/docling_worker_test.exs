defmodule Foresight.Ingestion.DoclingWorkerTest do
  # async: false — the OCR model directory tests set FORESIGHT_DOCLING_OCR_MODEL_DIR.
  use ExUnit.Case, async: false

  alias Foresight.Ingestion.DoclingWorker

  test "normalizes erlport charlist tuple responses" do
    response = {
      ~c"ok",
      %{
        ~c"markdown" => ~c"# Converted\n\nhello",
        ~c"metadata" => %{~c"title" => ~c"Converted Title", ~c"format" => ~c".pdf"}
      }
    }

    assert {:ok,
            %{
              markdown: "# Converted\n\nhello",
              metadata: %{"title" => "Converted Title", "format" => ".pdf"}
            }} = DoclingWorker.normalize_python_response(response)
  end

  test "normalizes erlport error tuples" do
    assert {:error, "boom"} = DoclingWorker.normalize_python_response({~c"error", ~c"boom"})
  end

  describe "the OCR model directory" do
    setup do
      previous = System.get_env("FORESIGHT_DOCLING_OCR_MODEL_DIR")
      System.delete_env("FORESIGHT_DOCLING_OCR_MODEL_DIR")

      on_exit(fn ->
        if previous,
          do: System.put_env("FORESIGHT_DOCLING_OCR_MODEL_DIR", previous),
          else: System.delete_env("FORESIGHT_DOCLING_OCR_MODEL_DIR")
      end)
    end

    test "is unset by default, so the wrapper is called with the path alone" do
      assert DoclingWorker.resolve_ocr_model_dir([]) == nil

      assert DoclingWorker.wrapper_args("/srv/doc.pdf", %{ocr_model_dir: nil}) ==
               [~c"/srv/doc.pdf"]
    end

    test "comes from the :ocr_model_dir start option and is passed to the wrapper" do
      dir = DoclingWorker.resolve_ocr_model_dir(ocr_model_dir: "/var/cache/rapidocr")
      assert dir == "/var/cache/rapidocr"

      assert DoclingWorker.wrapper_args("/srv/doc.pdf", %{ocr_model_dir: dir}) ==
               [~c"/srv/doc.pdf", ~c"/var/cache/rapidocr"]
    end

    test "falls back to FORESIGHT_DOCLING_OCR_MODEL_DIR, and the start option wins" do
      System.put_env("FORESIGHT_DOCLING_OCR_MODEL_DIR", "/env/rapidocr")

      assert DoclingWorker.resolve_ocr_model_dir([]) == "/env/rapidocr"

      assert DoclingWorker.resolve_ocr_model_dir(ocr_model_dir: "/opt/rapidocr") ==
               "/opt/rapidocr"
    end

    test "treats a blank value as unset" do
      System.put_env("FORESIGHT_DOCLING_OCR_MODEL_DIR", "  ")

      assert DoclingWorker.resolve_ocr_model_dir(ocr_model_dir: "") == nil
    end
  end

  describe "the OCR model directory, end to end through a real Python worker" do
    # A stub docling_wrapper on the worker's python_path echoes the arguments it
    # receives, so these tests prove what the worker actually sends to Python
    # without Docling installed.
    setup do
      previous = System.get_env("FORESIGHT_DOCLING_OCR_MODEL_DIR")
      System.delete_env("FORESIGHT_DOCLING_OCR_MODEL_DIR")

      dir = Path.join(System.tmp_dir!(), "docling-stub-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)

      File.write!(Path.join(dir, "docling_wrapper.py"), """
      def _s(value):
          if isinstance(value, bytes):
              return value.decode("utf-8")
          if isinstance(value, list):
              return "".join(chr(c) for c in value)
          return str(value)


      def parse_with_metadata(*args):
          echoed = "|".join(_s(a) for a in args)
          return ("ok", {"markdown": "argc=%d|%s" % (len(args), echoed), "metadata": {}, "chunks": []})
      """)

      on_exit(fn ->
        File.rm_rf(dir)

        if previous,
          do: System.put_env("FORESIGHT_DOCLING_OCR_MODEL_DIR", previous),
          else: System.delete_env("FORESIGHT_DOCLING_OCR_MODEL_DIR")
      end)

      python = System.find_executable("python3") || flunk("python3 is required for this test")
      %{stub_dir: dir, python: python}
    end

    defp start_worker(context, extra_opts) do
      name = Module.concat(__MODULE__, "Worker#{System.unique_integer([:positive])}")

      start_supervised!(
        {DoclingWorker,
         [name: name, python_path: context.stub_dir, python_executable: context.python] ++
           extra_opts}
      )

      name
    end

    test "with no directory the wrapper receives the path alone", context do
      name = start_worker(context, [])

      assert {:ok, %{markdown: "argc=1|/srv/doc.pdf"}} =
               DoclingWorker.parse_with_metadata("/srv/doc.pdf", name: name)
    end

    test "a configured directory reaches the wrapper as its second argument", context do
      name = start_worker(context, ocr_model_dir: "/var/cache/rapidocr")

      assert {:ok, %{markdown: "argc=2|/srv/doc.pdf|/var/cache/rapidocr"}} =
               DoclingWorker.parse_with_metadata("/srv/doc.pdf", name: name)
    end

    test "the environment variable reaches the wrapper, trimmed", context do
      System.put_env("FORESIGHT_DOCLING_OCR_MODEL_DIR", " /env/rapidocr ")
      name = start_worker(context, [])

      assert {:ok, %{markdown: "argc=2|/srv/doc.pdf|/env/rapidocr"}} =
               DoclingWorker.parse_with_metadata("/srv/doc.pdf", name: name)
    end

    test "a charlist directory is accepted", context do
      name = start_worker(context, ocr_model_dir: ~c"/var/cache/rapidocr")

      assert {:ok, %{markdown: "argc=2|/srv/doc.pdf|/var/cache/rapidocr"}} =
               DoclingWorker.parse_with_metadata("/srv/doc.pdf", name: name)
    end
  end
end
