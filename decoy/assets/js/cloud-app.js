(function () {
    var form = document.getElementById("gw-auth-form");
    var msg = document.getElementById("gw-auth-msg");
    if (form && msg) {
        form.addEventListener("submit", function (e) {
            e.preventDefault();
            msg.textContent = "Verifying hardware token...";
            setTimeout(function () {
                msg.textContent = "403 Forbidden: Client mTLS certificate required for this gateway.";
            }, 550);
        });
    }
})();
