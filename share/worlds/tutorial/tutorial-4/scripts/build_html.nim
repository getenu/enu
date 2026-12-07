lock = true
turn 180
up 1

# `html` puts HTML on a sign instead of Markdown, so a `<style>` can make it
# look however you like. It replaces the sign's message.
let card = say("", width = 3, height = 3)
card.html =
  """
  <style>
    body { margin: 0; font-family: sans-serif; }
    .card {
      margin: 0.6em;
      padding: 0.8em 1em;
      border-radius: 0.8em;
      background: linear-gradient(135deg, #3a1c71, #d76d77, #ffaf7b);
      color: white;
    }
    h1 { margin: 0 0 0.3em; font-size: 1.6em; }
    .row { display: flex; gap: 0.4em; margin-top: 0.6em; }
    .chip {
      flex: 1;
      padding: 0.3em;
      border-radius: 0.4em;
      text-align: center;
      font-weight: bold;
    }
    .red { background: #e0303a; }
    .green { background: #2fa84f; }
    .blue { background: #2f6fe0; }
    .chip:hover { background: white; color: #3a1c71; }
  </style>
  <div class="card">
    <h1>HTML</h1>
    <p>This sign is written in HTML, with CSS for the gradient, the rounded
      corners and the row of chips below. Point at a chip.</p>
    <div class="row">
      <div class="chip red">red</div>
      <div class="chip green">green</div>
      <div class="chip blue">blue</div>
    </div>
  </div>
  """
