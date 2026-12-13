import { app } from "@azure/functions";
import { randomUUID } from "node:crypto";
import { PutItemCommand, QueryCommand, GetItemCommand } from "@aws-sdk/client-dynamodb";
import { PutObjectCommand, GetObjectCommand } from "@aws-sdk/client-s3";
import { getSignedUrl } from "@aws-sdk/s3-request-presigner";
import { authenticate, AuthError } from "../auth.js";
import { ddb, s3, TABLE, BUCKET } from "../aws.js";

const MAX_BYTES = 10 * 1024 * 1024;
const ALLOWED_TYPES = ["application/pdf", "text/plain", "text/markdown", "image/png", "image/jpeg"];

// CORS is handled here (not in platform settings) so Terraform needs no unknown-at-plan values.
const ALLOWED_ORIGINS = (process.env.ALLOWED_ORIGINS ?? "").split(",").map((o) => o.trim()).filter(Boolean);

function corsHeaders(request) {
  const origin = request.headers.get("origin");
  if (!origin || !ALLOWED_ORIGINS.includes(origin)) return {};
  return {
    "Access-Control-Allow-Origin": origin,
    "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
    "Access-Control-Allow-Headers": "Authorization, Content-Type",
    "Access-Control-Max-Age": "3600",
    Vary: "Origin",
  };
}

// Wraps a handler with CORS, token validation and uniform error responses.
function secured(handler) {
  return async (request, context) => {
    const headers = corsHeaders(request);
    // 200 rather than 204: the Functions host drops custom headers on 204 responses.
    if (request.method === "OPTIONS") return { status: 200, body: "", headers };
    try {
      const user = await authenticate(request);
      return { ...(await handler(request, user, context)), headers };
    } catch (err) {
      if (err instanceof AuthError) {
        context.warn(err.message);
        return { status: 401, jsonBody: { error: "unauthorized" }, headers };
      }
      context.error(err);
      return { status: 500, jsonBody: { error: "internal error" }, headers };
    }
  };
}

const toNote = (item) => ({
  id: item.noteId.S,
  title: item.title?.S,
  course: item.course?.S,
  fileName: item.fileName?.S,
  status: item.status?.S,
  sizeBytes: item.sizeBytes ? Number(item.sizeBytes.N) : null,
  createdAt: item.createdAt?.S,
  uploadedAt: item.uploadedAt?.S ?? null,
});

// GET /api/notes – list the signed-in user's notes.
app.http("listNotes", {
  route: "notes",
  methods: ["GET", "OPTIONS"],
  authLevel: "anonymous",
  handler: secured(async (_request, user) => {
    const out = await ddb.send(new QueryCommand({
      TableName: TABLE,
      KeyConditionExpression: "ownerId = :o",
      ExpressionAttributeValues: { ":o": { S: user.userId } },
    }));
    const notes = (out.Items ?? []).map(toNote).sort((a, b) => b.createdAt.localeCompare(a.createdAt));
    return { jsonBody: { user: user.name, notes } };
  }),
});

// POST /api/notes – create a note record and return a presigned S3 upload URL.
app.http("createNote", {
  route: "notes",
  methods: ["POST"],
  authLevel: "anonymous",
  handler: secured(async (request, user) => {
    const body = await request.json().catch(() => ({}));
    const title = String(body.title ?? "").trim().slice(0, 120);
    const course = String(body.course ?? "").trim().slice(0, 40);
    const fileName = String(body.fileName ?? "").replace(/[^\w.\- ]/g, "_").slice(0, 100);
    const contentType = String(body.contentType ?? "");
    const size = Number(body.size ?? 0);

    if (!title || !fileName) return { status: 400, jsonBody: { error: "title and fileName are required" } };
    if (!ALLOWED_TYPES.includes(contentType)) return { status: 400, jsonBody: { error: "file type not allowed" } };
    if (!(size > 0 && size <= MAX_BYTES)) return { status: 400, jsonBody: { error: "file must be 1 byte - 10 MB" } };

    const noteId = randomUUID();
    const key = `uploads/${user.userId}/${noteId}/${fileName}`;

    await ddb.send(new PutItemCommand({
      TableName: TABLE,
      Item: {
        ownerId: { S: user.userId },
        noteId: { S: noteId },
        title: { S: title },
        course: { S: course || "-" },
        fileName: { S: fileName },
        status: { S: "PENDING" },
        createdAt: { S: new Date().toISOString() },
      },
    }));

    const uploadUrl = await getSignedUrl(
      s3,
      new PutObjectCommand({ Bucket: BUCKET, Key: key, ContentType: contentType }),
      { expiresIn: 300 }
    );
    return { status: 201, jsonBody: { id: noteId, uploadUrl } };
  }),
});

// GET /api/notes/{id}/download – presigned download URL for an uploaded note.
app.http("downloadNote", {
  route: "notes/{id}/download",
  methods: ["GET", "OPTIONS"],
  authLevel: "anonymous",
  handler: secured(async (request, user) => {
    const out = await ddb.send(new GetItemCommand({
      TableName: TABLE,
      Key: { ownerId: { S: user.userId }, noteId: { S: request.params.id } },
    }));
    if (!out.Item?.s3Key) return { status: 404, jsonBody: { error: "not found" } };

    const url = await getSignedUrl(s3, new GetObjectCommand({ Bucket: BUCKET, Key: out.Item.s3Key.S }), { expiresIn: 300 });
    return { jsonBody: { url } };
  }),
});
