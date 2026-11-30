import { uploadDoc } from "./api";

export const SAMPLE_DOCUMENTS = [
  {
    file: "sample_1_work_order_P-205B.pdf",
    label: "Work order — Pump P-205B",
    note: "seal failure, OISD-154",
    question: "What happened to P-205B?",
  },
  {
    file: "sample_2_inspection_K-330.pdf",
    label: "Inspection — Compressor K-330",
    note: "vibration, PESO",
    question: "What did the K-330 inspection find?",
  },
  {
    file: "sample_3_incident_INC-2026-050.pdf",
    label: "Incident — INC-2026-050",
    note: "links P-205B ↔ K-330",
    question: "How did the P-205B seal failure affect K-330?",
  },
];

export async function ingestSample(filename: string) {
  const response = await fetch(`/samples/${encodeURIComponent(filename)}`);
  if (!response.ok) throw new Error(`Could not load ${filename}`);
  const contents = await response.blob();
  return uploadDoc(new File([contents], filename, { type: "application/pdf" }));
}
