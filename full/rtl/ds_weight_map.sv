// Generated from deploy/files.json by deploy/physical.py --generate.
module ds_weight_map(input wire [7:0] slot, output reg [39:0] base, length);
    always @* begin
        case(slot)
            8'd1: begin base=40'h0800000000; length=40'd148030088; end
            8'd2: begin base=40'h0808d2d000; length=40'd1323858272; end
            8'd3: begin base=40'h0857bb5000; length=40'd7415462408; end
            8'd4: begin base=40'h0a11ba5000; length=40'd7415462408; end
            8'd5: begin base=40'h0bcbb95000; length=40'd7431657144; end
            8'd6: begin base=40'h0d86af7000; length=40'd7415462408; end
            8'd7: begin base=40'h0f40ae7000; length=40'd7415462408; end
            8'd8: begin base=40'h10faad7000; length=40'd7415462408; end
            8'd9: begin base=40'h12b4ac7000; length=40'd7415462408; end
            8'd10: begin base=40'h146eab7000; length=40'd7415462408; end
            8'd11: begin base=40'h1628aa7000; length=40'd7431657144; end
            8'd12: begin base=40'h17e3a09000; length=40'd7415462408; end
            8'd13: begin base=40'h199d9f9000; length=40'd7415464752; end
            8'd14: begin base=40'h1b579ea000; length=40'd7415464752; end
            8'd15: begin base=40'h1d119db000; length=40'd7415464752; end
            8'd16: begin base=40'h1ecb9cc000; length=40'd7415464752; end
            8'd17: begin base=40'h20859bd000; length=40'd7431659496; end
            8'd18: begin base=40'h224091f000; length=40'd7415464752; end
            8'd19: begin base=40'h23fa910000; length=40'd7415464752; end
            8'd20: begin base=40'h25b4901000; length=40'd7415464752; end
            8'd21: begin base=40'h276e8f2000; length=40'd7415464752; end
            8'd22: begin base=40'h29288e3000; length=40'd7415464752; end
            8'd23: begin base=40'h2ae28d4000; length=40'd7426416464; end
            8'd24: begin base=40'h2c9d336000; length=40'd7415464752; end
            8'd25: begin base=40'h2e57327000; length=40'd7415464752; end
            8'd26: begin base=40'h3011318000; length=40'd7415464752; end
            8'd27: begin base=40'h31cb309000; length=40'd7421040776; end
            8'd28: begin base=40'h338584b000; length=40'd7415464752; end
            8'd29: begin base=40'h353f83c000; length=40'd7415464752; end
            8'd30: begin base=40'h36f982d000; length=40'd7415464752; end
            8'd31: begin base=40'h38b381e000; length=40'd7421040776; end
            8'd32: begin base=40'h3a6dd60000; length=40'd7415464752; end
            8'd33: begin base=40'h3c27d51000; length=40'd7415464752; end
            8'd34: begin base=40'h3de1d42000; length=40'd7415464752; end
            8'd35: begin base=40'h3f9bd33000; length=40'd7395337384; end
            8'd36: begin base=40'h41549f2000; length=40'd7389761368; end
            8'd37: begin base=40'h430d15f000; length=40'd7389761368; end
            8'd38: begin base=40'h44c58cc000; length=40'd7389761368; end
            8'd39: begin base=40'h467e039000; length=40'd7395337384; end
            8'd40: begin base=40'h4836cf8000; length=40'd7389761368; end
            8'd41: begin base=40'h49ef465000; length=40'd7389761368; end
            8'd42: begin base=40'h4ba7bd2000; length=40'd7389761368; end
            8'd43: begin base=40'h4d6033f000; length=40'd1323837624; end
            8'd44: begin base=40'h4daf1c2000; length=40'd2652728736; end
            8'd45: begin base=40'h4e4d399000; length=40'd2573998176; end
            8'd46: begin base=40'h4ee6a5b000; length=40'd2706402896; end
            8'd47: begin base=40'h4f87f62000; length=40'd101535150936; end
            8'd48: begin base=40'h672beda000; length=40'd101537926640; end
            default: begin base=0; length=0; end
        endcase
    end
endmodule
