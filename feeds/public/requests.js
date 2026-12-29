// Requests to the server.

/** Return an Error with the reason that the server gave. */
export async function readFailure(response) {
  return new Error((await response.text()).trim());
}

/** Return the JSON answer, or throw an Error with the server's reason. */
export async function request(url, options) {
  const response = await fetch(url, options);
  if (!response.ok) {
    throw await readFailure(response);
  }
  return response.json();
}

export function post(url, body) {
  return request(url, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(body),
  });
}
