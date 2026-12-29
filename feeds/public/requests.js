// Requests to the server.

/** Return the JSON answer, or throw an Error with the server's reason. */
export async function request(url, options) {
  const response = await fetch(url, options);
  if (!response.ok) {
    throw new Error((await response.text()).trim());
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
