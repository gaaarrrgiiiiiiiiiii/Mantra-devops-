import { useState } from "react";
import { Loader2, CornerDownLeft } from "lucide-react";
import { useCopilot } from "../hooks/useCopilot";
import { ingestSample, SAMPLE_DOCUMENTS } from "../lib/samples";
import { AnswerView } from "./AnswerView";
import { Button } from "./ui/button";

export function Ask({ onIngest }: { onIngest: () => void }) {
  const [q, setQ] = useState("");
  const { busy, streaming, res, error, runStream } = useCopilot();
  const [loadingSample, setLoadingSample] = useState(false);
  const [sampleError, setSampleError] = useState<string | null>(null);
  const pending = busy || loadingSample;

  function submitQuestion() {
    if (pending || !q.trim()) return;
    setSampleError(null);
    void runStream(q);
  }

  async function trySample(sample: (typeof SAMPLE_DOCUMENTS)[number]) {
    if (pending) return;
    setQ(sample.question);
    setSampleError(null);
    setLoadingSample(true);
    try {
      await ingestSample(sample.file);
      await runStream(sample.question);
    } catch (err) {
      setSampleError((err as Error).message);
    } finally {
      setLoadingSample(false);
    }
  }

  return (
    <div className="flex flex-col gap-6">
      <div className="flex flex-col gap-3">
        <div className="relative">
          <textarea
            value={q}
            onChange={(e) => setQ(e.target.value)}
            onKeyDown={(e) => {
              if (e.key === "Enter" && (e.metaKey || e.ctrlKey)) {
                e.preventDefault();
                submitQuestion();
              }
            }}
            rows={3}
            placeholder="Ask about equipment, failures, procedures, incidents…"
            className="w-full resize-none rounded-lg border border-input bg-card px-4 py-3 text-base outline-none focus-visible:ring-2 focus-visible:ring-ring md:text-sm"
          />
          <span className="pointer-events-none absolute bottom-3 right-3 hidden items-center gap-1 font-mono text-[10px] text-muted-foreground sm:flex">
            <CornerDownLeft className="size-3" />⌘↵
          </span>
        </div>
        <div className="flex flex-wrap items-center gap-2">
          <Button onClick={submitQuestion} disabled={pending || !q.trim()}>
            {busy && <Loader2 className="size-4 animate-spin" />} Ask
          </Button>
        </div>
        <p className="text-xs text-muted-foreground">Try a sample question. Mantra indexes the matching sample PDF before answering.</p>
        <div className="flex flex-wrap gap-2">
          {SAMPLE_DOCUMENTS.map((sample) => (
            <Button key={sample.file} variant="outline" size="sm" onClick={() => void trySample(sample)} disabled={pending}>
              {sample.question}
            </Button>
          ))}
        </div>
      </div>

      {loadingSample && !busy && <p role="status" className="text-sm text-muted-foreground">Indexing the sample PDF…</p>}
      {(sampleError || (!loadingSample && error)) && (
        <div role="alert" className="rounded-md border border-destructive/40 px-3 py-2 text-sm text-destructive">{sampleError || error}</div>
      )}
      {res && (!loadingSample || busy) && !sampleError && <AnswerView res={res} streaming={streaming} />}
      {res?.confidence === "none" && !pending && !sampleError && (
        <div className="flex flex-wrap items-center gap-3 text-sm text-muted-foreground">
          <span>Upload a document about the equipment or incident you asked about.</span>
          <Button variant="outline" size="sm" onClick={onIngest}>Open Ingest</Button>
        </div>
      )}
    </div>
  );
}
