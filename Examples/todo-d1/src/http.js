export const json = (data, status = 200) => Response.json(data, { status });
export const error = (status, message) => Response.json({ error: message }, { status });
